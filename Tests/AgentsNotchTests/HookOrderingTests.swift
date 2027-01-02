import AgentsNotchCore
import Darwin
import Foundation
import Testing
@testable import AgentsNotch

struct HookOrderingTests {
    private let socket = FileManager.default.temporaryDirectory.appendingPathComponent("ord-\(UUID().uuidString.prefix(8))/a.sock")

    private func request(_ event: String, answer: Bool = false) -> HookRequest {
        HookRequest(provider: "claude-code", event: event, answer: answer, parentPID: 0, environment: [:],
                    payload: Data(#"{"session_id":"sequence","tool_name":"Bash","prompt":"A new turn"}"#.utf8))
    }

    @Test @MainActor func laterAcknowledgedHooksWaitForAnEarlierFragmentedSubmit() async throws {
        let runtime = AppRuntime(socketURL: socket, answering: { true })
        try runtime.startServer()
        defer { runtime.stop(); try? FileManager.default.removeItem(at: socket.deletingLastPathComponent()) }

        let submit = try #require(HookSocket.encodeRequest(request("UserPromptSubmit")))
        let permission = try #require(HookSocket.encodeRequest(request("PermissionRequest", answer: true)))
        let stop = request("Stop")
        let exchange = blockingClient { [socket] in
            let first = try HookSocket.connect(to: socket)
            defer { close(first) }
            try #require(HookSocket.writeAll(submit.prefix(1), to: first))
            let second = try HookSocket.connect(to: socket)
            defer { close(second) }
            HookSocket.setTimeout(second, SO_RCVTIMEO, seconds: 5)
            try #require(HookSocket.writeAll(permission, to: second))
            // Stop can be acknowledged before submit finishes, but the permission
            // must still be registered first so Stop retires its live connection.
            try #require(HookSocket.send(stop, to: socket, timeout: 1) == Data())
            try #require(HookSocket.writeAll(submit.dropFirst(), to: first))
            return HookSocket.read(from: second, limit: 128)
        }
        #expect(try await exchange.value == Data())
        let session = try #require(runtime.store.session("claude-code:sequence"))
        #expect(session.events.compactMap(\.hook) == [.stop, .permissionRequest, .userPromptSubmit])
        #expect(session.state == .completed && session.pendingReplies.isEmpty)
    }

    @Test @MainActor func quitDrainsAcknowledgedFramesEvenBehindUnfinishedInput() throws {
        let runtime = AppRuntime(socketURL: socket)
        try runtime.startServer()
        defer { try? FileManager.default.removeItem(at: socket.deletingLastPathComponent()) }
        let incomplete = try HookSocket.connect(to: socket)
        defer { close(incomplete) }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 1) == Data())
        runtime.stop()
        #expect(runtime.store.session("claude-code:sequence")?.state == .completed)
    }

    @Test func claimingAWaiterDoesNotGuaranteeSuccessfulDelivery() async throws {
        let id = UUID()
        let (registered, signal) = AsyncStream.makeStream(of: Void.self)
        let (result, delivery) = AsyncStream.makeStream(of: Bool.self)
        let finishPublish = DispatchSemaphore(value: 0)
        let server = HookServer(url: socket, handler: { _ in
            (.hold(id), {
                signal.yield()
                _ = finishPublish.wait(timeout: .now() + 5)
            })
        }, onHangUp: { _ in Issue.record("Disconnect overtook publication") })
        try server.start()
        defer {
            finishPublish.signal()
            server.stop()
            try? FileManager.default.removeItem(at: socket.deletingLastPathComponent())
        }
        let peer = try HookSocket.connect(to: socket)
        let frame = try #require(HookSocket.encodeRequest(request("PermissionRequest", answer: true)))
        try #require(HookSocket.writeAll(frame, to: peer))
        try await next(from: registered)
        close(peer)
        // A short write can fit in the socket buffer before the disconnect reaches
        // the server. Require a full-size reply so a partial write cannot count as delivery.
        let reply = Data(repeating: 0x20, count: 1_048_576)
        let claimed = server.submitAnswer(id, with: reply) { delivery.yield($0) }
        #expect(claimed)
        finishPublish.signal()
        #expect(try await next(from: result) == false)
    }
}
