import AgentsNotchCore
import Darwin
import Foundation
import os
import Testing
@testable import AgentsNotch

/// The relay and server over a real socket: passive replies, held answers, and hang-ups.
struct HookServerTests {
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

    private func next(from stream: AsyncStream<UUID>, timeout: Duration = .seconds(5)) async throws -> UUID {
        try await withThrowingTaskGroup(of: UUID.self) { group in
            group.addTask {
                var iterator = stream.makeAsyncIterator()
                guard let value = await iterator.next() else { throw CancellationError() }
                return value
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw CancellationError()
            }
            guard let first = try await group.next() else { throw CancellationError() }
            group.cancelAll()
            return first
        }
    }

    @Test func passiveReply() throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 2) == Data("passive".utf8))
    }

    @Test func heldConnectionReceivesTheAnswer() async throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        let reply = Task.detached { [socket] in HookSocket.send(request("Hold"), to: socket, timeout: 5) }
        let id = try await next(from: heldStream)
        #expect(server.answer(id, with: Data("allow".utf8)))
        #expect(await reply.value == Data("allow".utf8))
        #expect(!server.answer(id, with: Data("again".utf8)))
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
        #expect(!server.answer(id, with: Data("late".utf8)))
    }

    @Test func secondServerCannotStealALiveSocket() throws {
        let server = try server()
        defer { server.stop(); cleanup() }
        #expect(throws: HookSocket.Failure.self) { try self.server() }
        #expect(HookSocket.send(request("Stop"), to: socket, timeout: 2) == Data("passive".utf8))
    }
}
