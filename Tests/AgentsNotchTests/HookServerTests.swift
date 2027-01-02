import AgentsNotchCore
import Darwin
import Foundation
import os
import Testing
@testable import AgentsNotch

/// The relay and server over a real socket: passive replies, held answers, and hang-ups.
struct HookServerTests {
    private final class TestBundle {}

    let socket = FileManager.default.temporaryDirectory.appendingPathComponent("an-\(UUID().uuidString.prefix(8))/agent.sock")
    let heldStream: AsyncStream<UUID>
    let heldContinuation: AsyncStream<UUID>.Continuation
    let hangUpStream: AsyncStream<UUID>
    let hangUpContinuation: AsyncStream<UUID>.Continuation
    let hungUp = OSAllocatedUnfairLock<[UUID]>(initialState: [])

    init() {
        (heldStream, heldContinuation) = AsyncStream.makeStream(of: UUID.self)
        (hangUpStream, hangUpContinuation) = AsyncStream.makeStream(of: UUID.self)
    }

    private func request(_ event: String) -> HookRequest {
        HookRequest(provider: "claude-code", event: event, answer: true, parentPID: 0, environment: [:], payload: Data())
    }

    /// Replies "passive" to everything except `Hold` events, which it holds under a fresh id.
    private func server() throws -> HookServer {
        let server = HookServer(url: socket, handler: { [heldContinuation] request in
            guard request.event == "Hold" else { return (.reply(Data("passive".utf8)), {}) }
            let id = UUID()
            return (.hold(id), { heldContinuation.yield(id) })
        }, onHangUp: { [hungUp, hangUpContinuation] id in
            hungUp.withLock { $0.append(id) }
            hangUpContinuation.yield(id)
        })
        try server.start()
        return server
    }

    private func cleanup() {
        try? FileManager.default.removeItem(at: socket.deletingLastPathComponent())
    }

    @Test func passiveReply() throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 2) == Data("passive".utf8))
    }

    @Test(arguments: [AgentProvider.codex, .claudeCode])
    func relayProbeRequiresALiveAppAndPublishesNoActivity(_ provider: AgentProvider) throws {
        let relay = Bundle(for: TestBundle.self).bundleURL.deletingLastPathComponent().appendingPathComponent("AgentsNotchHook")
        if case .passed = Integrations.runRelayTest(relay: relay, provider: provider, socket: socket) {
            Issue.record("The relay's offline fallback cannot prove the app is listening")
        }

        let server = HookServer(url: socket, handler: { request in
            AppRuntime.respond(to: request, answering: true,
                               publish: { _ in Issue.record("A probe must not count as a provider event") },
                               report: { _ in Issue.record("A probe must not produce a hook warning") })
        }, onHangUp: { _ in })
        try server.start()
        defer { server.stop(); cleanup() }
        if case let .failed(message) = Integrations.runRelayTest(relay: relay, provider: provider, socket: socket) {
            Issue.record("Live relay test failed: \(message)")
        }
    }

    @Test(arguments: ["Stop", "Interrupt"])
    @MainActor func overlappingPermissionsRejectStaleActionsAndReleaseOnTurnEnd(_ end: String) async throws {
        let runtime = AppRuntime(socketURL: socket, answering: { true })
        try runtime.startServer()
        defer { runtime.stop(); cleanup() }
        let sessionID = "claude-code:overlap"
        runtime.store.onChange = { [weak runtime, heldContinuation] in
            if let id = runtime?.store.session(sessionID)?.pendingReply?.id { heldContinuation.yield(id) }
        }
        func send(_ event: String) -> Task<Data?, Error> {
            var request = request(event)
            request.payload = Data(#"{"session_id":"overlap","tool_name":"Bash"}"#.utf8)
            return blockingClient { [socket, request] in HookSocket.send(request, to: socket, timeout: 5) }
        }

        let first = send("PermissionRequest")
        let firstID = try await next(from: heldStream)
        let staleView = try #require(runtime.store.session(sessionID))
        let second = send("PermissionRequest")
        let secondID = try await next(from: heldStream)
        runtime.notifications.onAnswer(sessionID, firstID, .allow)
        runtime.answer(staleView, .allow)
        #expect(runtime.store.session(sessionID)?.pendingReplies.map(\.id) == [firstID, secondID])

        runtime.notifications.onAnswer(sessionID, secondID, .deny)
        let denial = try #require(try await second.value)
        #expect(String(decoding: denial, as: UTF8.self).contains(#""behavior":"deny""#))
        #expect(runtime.store.session(sessionID)?.pendingReply?.id == firstID)
        #expect(try await send(end).value == Data())
        #expect(try await first.value == Data())
        let settled = try #require(runtime.store.session(sessionID))
        #expect(settled.state == .completed)
        #expect(runtime.store.attentionSessions.isEmpty)
        #expect((runtime.store.collapsedSummary.finishedAnnouncement != nil) == (end == "Stop"))
        #expect(Notifications.shouldNotifyCompletion(settled, threshold: 0) == (end == "Stop"))
    }

    @Test func heldConnectionReceivesTheAnswer() async throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        let reply = blockingClient { [socket] in HookSocket.send(request("Hold"), to: socket, timeout: 5) }
        let id = try await next(from: heldStream)
        #expect(server.submitAnswer(id, with: Data("allow".utf8)))
        #expect(try await reply.value == Data("allow".utf8))
        #expect(!server.submitAnswer(id, with: Data("again".utf8)))
        #expect(hungUp.withLock { $0 }.isEmpty)
    }

    @Test func relayHangUpIsReported() async throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        let client = try HookSocket.connect(to: socket)
        var clientClosed = false
        defer { if !clientClosed { close(client) } }
        let body = try JSONEncoder().encode(request("Hold")) + [HookSocket.newline]
        #expect(HookSocket.writeAll(body, to: client))
        let id = try await next(from: heldStream)
        close(client)
        clientClosed = true
        let reported = try await next(from: hangUpStream)
        #expect(reported == id)
        #expect(!server.submitAnswer(id, with: Data("late".utf8)))
    }

    @Test func secondServerCannotStealALiveSocket() throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        #expect(throws: HookSocket.Failure.self) { try self.server() }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 2) == Data("passive".utf8))
    }
}
