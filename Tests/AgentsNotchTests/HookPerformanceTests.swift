import AgentsNotchCore
import Darwin
import Foundation
import os
import Testing
@testable import AgentsNotch

struct HookPerformanceTests {
    private final class TestBundle {}

    private var relayBinary: URL {
        Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appendingPathComponent("AgentsNotchHook")
    }

    private func tempDir(_ prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(UUID().uuidString.prefix(8))")
    }

    private func runProcess(
        _ executable: String, arguments: [String], stdin: Data? = nil, environment: [String: String]? = nil
    ) throws -> (status: Int32, stdout: Data, stderr: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = environment }
        let outPipe = Pipe(); let errPipe = Pipe()
        process.standardOutput = outPipe; process.standardError = errPipe
        let inPipe = Pipe()
        process.standardInput = stdin == nil ? FileHandle.nullDevice : inPipe
        try process.run()
        if let stdin {
            DispatchQueue.global(qos: .userInitiated).async {
                try? inPipe.fileHandleForWriting.write(contentsOf: stdin)
                try? inPipe.fileHandleForWriting.close()
            }
        }
        let stdout = outPipe.fileHandleForReading.readDataToEndOfFile()
        let stderr = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, stdout, stderr)
    }

    private func findExecutable(_ name: String) -> String? {
        let paths = (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return paths.map { "\($0)/\(name)" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @Test func v2BinaryAndLegacyNDJSONFramingRoundTrip() throws {
        let dir = tempDir("wire"); let sock = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let received = OSAllocatedUnfairLock(initialState: [HookRequest]())
        let server = HookServer(url: sock, handler: { req in
            received.withLock { $0.append(req) }
            return (.reply(Data("ok\n".utf8)), {})
        }, onHangUp: { _ in })
        try server.start(); defer { server.stop() }

        let largePayload = Data(repeating: 0x61, count: 262_144)
        let v2 = HookRequest(
            provider: "codex", event: "PreToolUse", answer: false, parentPID: 4242,
            environment: ["TERM_PROGRAM": "ghostty", "UNLISTED_SECRET": "nope"], payload: largePayload
        )
        #expect(HookSocket.encodeRequest(v2)?.first == HookSocket.v2Magic)
        #expect(HookSocket.send(v2, to: sock, timeout: 2) == Data("ok\n".utf8))

        let legacy = HookRequest(
            provider: "claude-code", event: "Stop", answer: true, parentPID: 77,
            environment: ["TMUX_PANE": "%1"], payload: Data(#"{"session_id":"legacy"}"#.utf8)
        )
        let fd = try HookSocket.connect(to: sock)
        defer { close(fd) }
        let ndjson = try JSONEncoder().encode(legacy) + [HookSocket.newline]
        #expect(HookSocket.writeAll(ndjson, to: fd))
        #expect(HookSocket.read(from: fd, limit: 1024) == Data("ok\n".utf8))

        let captured = received.withLock { $0 }
        #expect(captured.count == 2)
        #expect(captured[0].provider == "codex" && captured[0].parentPID == 4242)
        #expect(captured[0].environment == ["TERM_PROGRAM": "ghostty"])
        #expect(captured[0].payload == largePayload)
        #expect(captured[1].provider == "claude-code" && captured[1].answer == true)
        #expect(captured[1].payload == Data(#"{"session_id":"legacy"}"#.utf8))

        let oversized = HookRequest(
            provider: "codex", event: "Stop", answer: false, parentPID: 0,
            environment: [:], payload: Data(count: HookRequest.maximumPayloadBytes + 1)
        )
        #expect(HookSocket.encodeRequest(oversized) == nil)
    }

    @Test func cRelayLinksOnlyLibSystem() throws {
        let result = try runProcess("/usr/bin/otool", arguments: ["-L", relayBinary.path])
        #expect(result.status == 0)
        let libs = String(decoding: result.stdout, as: UTF8.self)
            .split(whereSeparator: \.isNewline).dropFirst()
            .map { $0.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? "" }
        #expect(libs == ["/usr/lib/libSystem.B.dylib"])
    }

    private func next<T: Sendable>(from stream: AsyncStream<T>, timeout: Duration = .seconds(5)) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                guard let value = await iterator.next() else { throw CancellationError() }
                return value
            }
            group.addTask { try await Task.sleep(for: timeout); throw CancellationError() }
            guard let first = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return first
        }
    }

    @Test func cRelayForwardsV2EnvAnswersAndDrainsOversizedInput() async throws {
        let dir = tempDir("crelay"); let sock = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let claudeOffline = try runProcess(relayBinary.path, arguments: ["--provider", "claude-code", "--socket", sock.path])
        #expect(claudeOffline.status == 0 && claudeOffline.stdout.isEmpty)
        let agOffline = try runProcess(
            relayBinary.path, arguments: ["--provider", "antigravity", "--event", "Stop", "--socket", sock.path]
        )
        #expect(agOffline.status == 0 && agOffline.stdout == Data("{\"decision\":\"stop\"}\n".utf8))
        let codexOffline = try runProcess(relayBinary.path, arguments: ["--provider", "codex", "--socket", sock.path])
        #expect(codexOffline.status == 0 && codexOffline.stdout == Data("{}\n".utf8))

        let received = OSAllocatedUnfairLock(initialState: [HookRequest]())
        let (heldStream, heldCont) = AsyncStream.makeStream(of: UUID.self)
        let server = HookServer(url: sock, handler: { req in
            received.withLock { $0.append(req) }
            if req.answer {
                let id = UUID()
                return (.hold(id), { heldCont.yield(id) })
            }
            return (.reply(Data("{\"relay\":\"live\"}\n".utf8)), {})
        }, onHangUp: { _ in })
        try server.start(); defer { server.stop() }

        let payload = Data(#"{"session_id":"c1","hook_event_name":"PreToolUse"}"#.utf8)
        let live = try runProcess(
            relayBinary.path,
            arguments: ["--provider", "codex", "--event", "PreToolUse", "--socket", sock.path],
            stdin: payload,
            environment: ["TERM_PROGRAM": "ghost\"ty\\n\t", "IGNORED_KEY": "secret"]
        )
        #expect(live.status == 0 && live.stdout == Data("{\"relay\":\"live\"}\n".utf8))
        let first = try #require(received.withLock { $0.first })
        #expect(first.provider == "codex" && first.event == "PreToolUse" && !first.answer && first.parentPID > 0)
        #expect(first.environment == ["TERM_PROGRAM": "ghost\"ty\\n\t"])
        #expect(first.payload == payload)

        let answerTask = Task.detached { [relayBinary, sock] in
            try self.runProcess(
                relayBinary.path, arguments: ["--provider", "claude-code", "--answer", "--socket", sock.path], stdin: payload
            )
        }
        let id = try await next(from: heldStream)
        #expect(server.answer(id, with: Data("{\"decision\":\"allow\"}\n".utf8)))
        let answerOut = try await answerTask.value
        #expect(answerOut.status == 0 && answerOut.stdout == Data("{\"decision\":\"allow\"}\n".utf8))

        let big = Data(repeating: 0x78, count: HookRequest.maximumPayloadBytes + 1024)
        let overflow = try runProcess(relayBinary.path, arguments: ["--provider", "codex", "--socket", sock.path], stdin: big)
        #expect(overflow.status == 0 && overflow.stdout == Data("{}\n".utf8))
        #expect(received.withLock { $0.count } == 2)
    }

    @Test func hookServerClosesPassiveReplyBeforePublishFinishes() throws {
        let dir = tempDir("closepub"); let sock = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let publishStarted = DispatchSemaphore(value: 0)
        let releasePublish = DispatchSemaphore(value: 0)
        let publishDone = DispatchSemaphore(value: 0)
        let server = HookServer(url: sock, handler: { _ in
            (.reply(Data("{}\n".utf8)), {
                publishStarted.signal()
                _ = releasePublish.wait(timeout: .now() + 5)
                publishDone.signal()
            })
        }, onHangUp: { _ in })
        try server.start(); defer { server.stop() }

        let req = HookRequest(provider: "codex", event: "Stop", answer: false, parentPID: 0, environment: [:], payload: Data())
        #expect(HookSocket.send(req, to: sock, timeout: 2) == Data("{}\n".utf8))
        #expect(publishStarted.wait(timeout: .now() + 2) == .success)
        releasePublish.signal()
        #expect(publishDone.wait(timeout: .now() + 2) == .success)
    }

    @Test func hookServerStopUnblocksHeldWaiters() async throws {
        let dir = tempDir("stopwait"); let sock = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let (heldStream, heldCont) = AsyncStream.makeStream(of: UUID.self)
        let server = HookServer(url: sock, handler: { _ in
            let id = UUID()
            return (.hold(id), { heldCont.yield(id) })
        }, onHangUp: { _ in })
        try server.start()

        let req = HookRequest(
            provider: "claude-code", event: "PermissionRequest", answer: true, parentPID: 0, environment: [:], payload: Data()
        )
        let client = Task.detached { HookSocket.send(req, to: sock, timeout: 5) }
        _ = try await next(from: heldStream)
        server.stop()
        #expect(await client.value == Data())
    }

    @Test func openCodePluginValidatesSyntaxAndSpeaksV2OverLiveSocket() async throws {
        let dir = tempDir("opencode"); let sock = dir.appendingPathComponent("agent.sock")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plugin = dir.appendingPathComponent("agentnotch.mjs")
        try OpenCodePluginTemplate.data(socketURL: sock, answering: true).write(to: plugin)

        if let node = findExecutable("node") {
            let check = try runProcess(node, arguments: ["--check", plugin.path])
            #expect(check.status == 0, "node --check failed: \(String(decoding: check.stderr, as: UTF8.self))")
        }

        guard let bun = findExecutable("bun") else { return }
        let received = OSAllocatedUnfairLock(initialState: [HookRequest]())
        let (emitStream, emitCont) = AsyncStream.makeStream(of: Bool.self)
        let (heldStream, heldCont) = AsyncStream.makeStream(of: UUID.self)
        let server = HookServer(url: sock, handler: { req in
            received.withLock { $0.append(req) }
            if req.answer {
                let id = UUID()
                return (.hold(id), { heldCont.yield(id) })
            }
            return (.reply(Data("{}\n".utf8)), { emitCont.yield(true) })
        }, onHangUp: { _ in })
        try server.start(); defer { server.stop() }

        let pluginPathJSON = String(decoding: try JSONEncoder().encode(plugin.path), as: UTF8.self)
        let script = """
        import { AgentNotchPlugin } from \(pluginPathJSON);
        const hooks = await AgentNotchPlugin({ directory: "/repo" });
        await hooks["tool.execute.before"]({ sessionID: "oc1", tool: "bash" }, { args: { command: "ls" } });
        const out = { status: "ask" };
        await hooks["permission.ask"]({ sessionID: "oc1", type: "bash", metadata: { command: "ls" } }, out);
        process.stdout.write(out.status);
        """
        let bunTask = Task.detached { try self.runProcess(bun, arguments: ["-e", script]) }
        #expect(try await next(from: emitStream))
        let id = try await next(from: heldStream)
        let allowJSON = Data(
            #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#.utf8
        )
        #expect(server.answer(id, with: allowJSON + Data("\n".utf8)))
        let bunOut = try await bunTask.value
        #expect(bunOut.status == 0, "bun stderr: \(String(decoding: bunOut.stderr, as: UTF8.self))")
        #expect(String(decoding: bunOut.stdout, as: UTF8.self) == "allow")
        let all = received.withLock { $0 }
        #expect(all.count == 2 && all.allSatisfy { $0.provider == "opencode" && $0.parentPID > 0 })
    }

    @Test func hookServerHandlesHundredConnectionBurstWithoutDrops() async throws {
        let dir = tempDir("burst"); let sock = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }
        let received = OSAllocatedUnfairLock(initialState: 0)
        let server = HookServer(url: sock, handler: { _ in
            received.withLock { $0 += 1 }
            return (.reply(Data("{}\n".utf8)), {})
        }, onHangUp: { _ in })
        try server.start(); defer { server.stop() }

        let total = 100
        let succeeded = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for idx in 0..<total {
                group.addTask {
                    let req = HookRequest(
                        provider: "opencode", event: "PreToolUse", answer: false, parentPID: 0,
                        environment: [:], payload: Data("{\"session_id\":\"b\(idx)\"}".utf8)
                    )
                    return HookSocket.send(req, to: sock, timeout: 2) == Data("{}\n".utf8)
                }
            }
            var ok = 0
            for await result in group where result { ok += 1 }
            return ok
        }
        #expect(succeeded == total)
        #expect(received.withLock { $0 } == total)
    }
}
