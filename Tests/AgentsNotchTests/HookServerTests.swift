import AgentsNotchCore
import Foundation
import os
import Testing
@testable import AgentsNotch

/// The relay and server over a real socket: passive replies, held answers, and hang-ups.
struct HookServerTests {
    let socket = FileManager.default.temporaryDirectory.appendingPathComponent("an-\(UUID().uuidString.prefix(8))/agent.sock")
    let held = OSAllocatedUnfairLock<UUID?>(initialState: nil)
    let hungUp = OSAllocatedUnfairLock<[UUID]>(initialState: [])

    private func request(_ event: String) -> HookRequest {
        HookRequest(provider: "claude-code", event: event, answer: true, parentPID: 0, environment: [:], payload: Data())
    }

    /// Replies "passive" to everything except `Hold` events, which it holds under a fresh id.
    private func server() throws -> HookServer {
        let server = HookServer(url: socket, handler: { [held] request in
            guard request.event == "Hold" else { return (.reply(Data("passive".utf8)), {}) }
            let id = UUID()
            return (.hold(id), { held.withLock { $0 = id } })
        }, onHangUp: { [hungUp] id in hungUp.withLock { $0.append(id) } })
        try server.start()
        return server
    }

    private func waitFor<T: Sendable>(_ value: () -> T?) async throws -> T {
        for _ in 0..<200 {
            if let value = value() { return value }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw CancellationError()
    }

    @Test func passiveReply() throws {
        let server = try server()
        defer { server.stop() }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 2) == Data("passive".utf8))
    }

    @Test func heldConnectionReceivesTheAnswer() async throws {
        let server = try server()
        defer { server.stop() }
        let reply = Task.detached { [socket] in HookSocket.send(request("Hold"), to: socket, timeout: 5) }
        let id = try await waitFor { held.withLock { $0 } }
        #expect(server.answer(id, with: Data("allow".utf8)))
        #expect(await reply.value == Data("allow".utf8))
        #expect(!server.answer(id, with: Data("again".utf8)))
        #expect(hungUp.withLock { $0 }.isEmpty)
    }

    @Test func relayHangUpIsReported() async throws {
        let server = try server()
        defer { server.stop() }
        _ = Task.detached { [socket] in HookSocket.send(request("Hold"), to: socket, timeout: 1) }
        let id = try await waitFor { held.withLock { $0 } }
        let reported = try await waitFor { hungUp.withLock { $0.first } }
        #expect(reported == id)
        #expect(!server.answer(id, with: Data("late".utf8)))
    }

    @Test func secondServerCannotStealALiveSocket() throws {
        let server = try server()
        defer { server.stop() }
        #expect(throws: HookSocket.Failure.self) { try self.server() }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 2) == Data("passive".utf8))
    }
}
