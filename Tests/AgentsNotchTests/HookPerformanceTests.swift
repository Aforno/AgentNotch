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

    @Test func cRelayForwardsV2EnvAnswersAndDrainsOversizedInput() async throws {
        let dir = tempDir("crelay"); let sock = dir.appendingPathComponent("agent.sock")
        defer { try? FileManager.default.removeItem(at: dir) }

        let claudeOffline = try runProcess(relayBinary.path, arguments: ["--provider", "claude-code", "--socket", sock.path])
        #expect(claudeOffline.status == 0 && claudeOffline.stdout.isEmpty)
        let desktop = try runProcess(relayBinary.path, arguments: ["--provider", "cursor", "--socket", sock.path])
        #expect(desktop.status == 0 && desktop.stdout.isEmpty)
        #expect(HookRequest.passiveResponse(provider: "cursor", event: "preToolUse") == desktop.stdout)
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

        let answerTask = blockingClient { [relayBinary, sock] in
            try self.runProcess(
                relayBinary.path, arguments: ["--provider", "claude-code", "--answer", "--socket", sock.path], stdin: payload
            )
        }
        let id = try await next(from: heldStream)
        #expect(server.submitAnswer(id, with: Data("{\"decision\":\"allow\"}\n".utf8)))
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
        let client = blockingClient { HookSocket.send(req, to: sock, timeout: 5) }
        _ = try await next(from: heldStream)
        server.stop()
        #expect(try await client.value == Data())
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
        let (events, published) = AsyncStream.makeStream(of: (HookRequest, UUID?).self)
        let server = HookServer(url: sock, handler: { req in
            if req.answer {
                let id = UUID()
                return (.hold(id), { published.yield((req, id)) })
            }
            return (.reply(Data("{}\n".utf8)), { published.yield((req, nil)) })
        }, onHangUp: { _ in })
        try server.start(); defer { server.stop() }

        let pluginPathJSON = String(decoding: try JSONEncoder().encode(plugin.path), as: UTF8.self)
        let script = """
        import plugin from \(pluginPathJSON);
        const hooks = await plugin.server({ directory: "/repo" });
        const cyclic = {};
        cyclic.self = cyclic;
        for (const metadata of [cyclic, { count: 1n }]) {
          await hooks["tool.execute.before"]({ sessionID: "oc1", tool: "bash" }, { args: metadata });
          const fallback = { status: "ask" };
          await hooks["permission.ask"]({ sessionID: "oc1", type: "bash", metadata }, fallback);
          if (fallback.status !== "ask") throw Error("Unexpected permission decision");
        }
        await hooks["tool.execute.before"]({ sessionID: "oc1", tool: "write" }, { args: { content: "x".repeat(262144) } });
        const out = { status: "ask" };
        const answer = hooks["permission.ask"]({ sessionID: "oc1", type: "bash", metadata: { command: "ls" }, time: { created: 12345 } }, out);
        await hooks["tool.execute.after"]({ sessionID: "oc1", tool: "write" });
        await answer;
        process.stdout.write(out.status);
        """
        let bunTask = blockingClient { try self.runProcess(bun, arguments: ["-e", script]) }
        // A held permission must neither overtake a large write nor block a later hook.
        let first = try await next(from: events)
        let second = try await next(from: events)
        let third = try await next(from: events)
        let requests = [first.0, second.0, third.0]
        #expect(requests.allSatisfy { $0.provider == "opencode" && $0.parentPID > 0 })
        #expect(HookPayload.decode(from: first.0.payload).payload?.timestamp != nil)
        #expect(HookPayload.decode(from: second.0.payload).payload?.timestamp == Date(timeIntervalSince1970: 12345))
        let names = requests.compactMap { HookPayload.decode(from: $0.payload).rawEvent }
        #expect(names == ["PreToolUse", "PermissionRequest", "PostToolUse"])
        let id = try #require(second.1)
        let allowJSON = Data(
            #"{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}"#.utf8
        )
        #expect(server.submitAnswer(id, with: allowJSON + Data("\n".utf8)))
        let bunOut = try await bunTask.value
        #expect(bunOut.status == 0, "bun stderr: \(String(decoding: bunOut.stderr, as: UTF8.self))")
        #expect(String(decoding: bunOut.stdout, as: UTF8.self) == "allow")
    }

    @Test(arguments: [false, true])
    func openCodeV2ForwardsEventsAndAnswersOnlyUndecidedPermissions(answering: Bool) async throws {
        guard let bun = findExecutable("bun") else { return }
        let dir = tempDir("oc2")
        let sock = dir.appendingPathComponent("agent.sock")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let plugin = dir.appendingPathComponent("bridge.mjs")
        try OpenCodePluginTemplate.data(socketURL: sock, answering: answering).write(to: plugin)

        let (events, published) = AsyncStream.makeStream(of: HookRequest.self)
        let server = HookServer(url: sock, handler: { request in
            let output = request.answer ? #"{"hookSpecificOutput":{"decision":{"behavior":"deny"}}}"# : "{}"
            return (.reply(Data(output.utf8)), { published.yield(request) })
        }, onHangUp: { _ in })
        try server.start()
        defer { server.stop() }
        let path = String(decoding: try JSONEncoder().encode(plugin.path), as: UTF8.self)
        let script = """
        import plugin from \(path)
        const hooks = {}
        const domain = { hook(name, fn) { hooks[name] = fn } }
        const sessionID = "oc2"
        let signal, ready, subscriptions = 0
        const received = new Promise(resolve => { ready = resolve })
        const cleanup = await plugin.setup({
          location: { directory: "/repo" }, tool: domain, permission: domain,
          event: { async *subscribe(options) {
            signal = options.signal
            if (++subscriptions === 1) return
            const event = (type, data) => ({ type, data: { sessionID, ...data } })
            yield { ...event("session.created"), location: { directory: "/other" } }
            yield event("session.created", { parentID: "parent" })
            yield { type: "form.created", data: { form: { sessionID: "global" } } }
            yield event("form.cancelled", { sessionID: "global" })
            yield { ...event("session.created"), location: { directory: "/repo", workspaceID: "other" } }
            yield event("session.inbox.enqueued", { inboxID: "a", item: { type: "user", payload: { text: "Read this" } } })
            yield { type: "form.created", data: { form: { sessionID, title: "Choose", fields: [{ title: "" }] } } }
            yield event("form.replied")
            yield event("session.inbox.delivered", { inboxID: "a" })
            yield event("session.inbox.enqueued", { inboxID: "b", item: { type: "user", payload: { text: "Queued" } } })
            yield event("session.inbox.cancelled", { inboxID: "b" })
            yield event("session.inbox.enqueued", { inboxID: "c", item: { type: "synthetic" } })
            yield event("session.inbox.delivered", { inboxID: "c" })
            yield event("permission.replied", { reply: "reject" })
            yield event("session.execution.failed", { error: { message: "Failed" } })
            yield event("session.execution.interrupted", { reason: "user" })
            ready()
          } },
        })
        await received
        const tool = { sessionID, id: "call", tool: "read", input: { filePath: "a" } }
        await hooks["execute.before"](tool)
        await hooks["execute.after"]({ ...tool, status: "error", error: { message: "missing" } })
        for (const effect of ["allow", "deny", "ask"]) {
          const event = { sessionID, effect, action: "read" }
          await hooks.evaluate(event)
          if (event.effect !== (effect === "ask" && \(answering) ? "deny" : effect)) throw Error("Unexpected decision")
        }
        await cleanup()
        if (!signal.aborted) throw Error("Subscription left active")
        """
        let run = blockingClient { try self.runProcess(bun, arguments: ["-e", script]) }
        var requests: [HookRequest] = []
        let expected: [HookEventName] = [
            .sessionStart, .notification, .userPromptSubmit, .userPromptSubmit, .permissionDenied, .stopFailure,
            .stopCancelled, .preToolUse, .postToolUseFailure, .permissionRequest,
        ]
        for _ in expected { requests.append(try await next(from: events)) }
        let output = try await run.value
        #expect(output.status == 0, "bun stderr: \(String(decoding: output.stderr, as: UTF8.self))")
        let mapped = requests.compactMap { HookMapper.intake($0, home: dir)?.events.first }
        #expect(mapped.compactMap(\.hook) == expected)
        #expect(mapped.first?.parentSessionId == "opencode:parent")
        #expect(mapped.first { $0.hook == .notification }?.activity == "Choose")
        #expect(mapped.compactMap(\.task).contains("Read this"))
        #expect(requests.filter(\.answer).count == (answering ? 1 : 0))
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
