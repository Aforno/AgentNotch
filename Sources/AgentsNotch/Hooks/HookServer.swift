import AgentsNotchCore
import Darwin
import Foundation
import os

/// Accepts hook relays on `agent.sock`. Each connection carries one
/// `HookRequest`; the server answers immediately, or holds the connection
/// open as a waiter until `answer(_:with:)` or the relay hangs up.
/// Unchecked: `source` is only touched by `start` and `stop` on the main actor;
/// all other state is immutable or behind `held`'s lock.
final class HookServer: @unchecked Sendable {
    enum Response {
        case reply(Data)
        case hold(UUID)
    }

    /// Runs on a background queue per connection. `publish` runs after the
    /// reply is written or the waiter is registered, so an answer never races it.
    typealias Handler = @Sendable (HookRequest) -> (response: Response, publish: @Sendable () -> Void)

    private let url: URL
    private let handler: Handler
    private let onHangUp: @Sendable (UUID) -> Void
    private let queue = DispatchQueue(label: "agentnotch.hooks", qos: .userInitiated, attributes: .concurrent)
    /// Each reader owns its descriptor until it removes its waiter under this lock.
    private let held = OSAllocatedUnfairLock(initialState: [UUID: Int32]())
    private var source: DispatchSourceRead?

    init(url: URL = HookSocket.defaultURL, handler: @escaping Handler, onHangUp: @escaping @Sendable (UUID) -> Void) {
        self.url = url
        self.handler = handler
        self.onHangUp = onHangUp
    }

    deinit { stop() }

    func start() throws {
        let listener = try HookSocket.listen(at: url)
        let fd = listener.descriptor
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            while case let client = accept(fd, nil, nil), client >= 0 {
                queue.async { self.serve(client) }
            }
        }
        source.setCancelHandler { withExtendedLifetime(listener) {} }
        source.resume()
        self.source = source
    }

    func stop() {
        source?.cancel()
        source = nil
        // Wake held readers; each closes its own descriptor.
        held.withLock { $0.values.forEach { shutdown($0, SHUT_RDWR) } }
    }

    /// Claims the waiter and reports whether its decision actually reached the socket.
    @discardableResult
    func answer(_ id: UUID, with output: Data) -> Bool {
        held.withLock { waiting in
            guard let fd = waiting.removeValue(forKey: id) else { return false }
            let delivered = HookSocket.writeAll(output, to: fd)
            shutdown(fd, SHUT_RDWR)
            return delivered
        }
    }

    private func serve(_ fd: Int32) {
        defer { close(fd) }
        // Accepted sockets inherit the listener's O_NONBLOCK; these reads must block.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        HookSocket.setNoSigPipe(fd)
        HookSocket.setTimeout(fd, SO_SNDTIMEO, seconds: 1)
        HookSocket.setTimeout(fd, SO_RCVTIMEO, seconds: 2)
        guard let body = HookSocket.read(from: fd, limit: HookRequest.maximumPayloadBytes * 2, through: HookSocket.newline),
              let request = try? JSONDecoder().decode(HookRequest.self, from: body)
        else { return }
        let (response, publish) = handler(request)
        switch response {
        case let .reply(output):
            HookSocket.writeAll(output, to: fd)
            publish()
        case let .hold(id):
            held.withLock { $0[id] = fd }
            publish()
            // The relay sends nothing more: this read returns when it hangs up,
            // times out, or `answer` shuts the read side down.
            HookSocket.setTimeout(fd, SO_RCVTIMEO, seconds: HookRequest.answerTimeoutSeconds + 5)
            var byte: UInt8 = 0
            _ = read(fd, &byte, 1)
            if held.withLock({ $0.removeValue(forKey: id) }) != nil { onHangUp(id) }
        }
    }
}
