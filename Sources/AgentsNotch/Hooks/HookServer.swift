import AgentsNotchCore
import Darwin
import Foundation
import os

/// Accepts hook relays on `agent.sock`. Each connection carries one
/// `HookRequest`; the server answers immediately (closing before `publish`), or
/// holds the connection open via `DispatchSourceRead` until `answer(_:with:)`
/// or the relay hangs up.
/// Unchecked: `source` is only touched by `start` and `stop` on the main actor;
/// all other state is immutable or behind `held`'s lock.
final class HookServer: @unchecked Sendable {
    enum Response {
        case reply(Data)
        case hold(UUID)
    }

    /// Runs on a background queue per connection. `publish` runs after the
    /// reply is written and closed, or after the waiter is registered.
    typealias Handler = @Sendable (HookRequest) -> (response: Response, publish: @Sendable () -> Void)

    /// Owned exclusively by `held`; `output` is written before canceling `readSource`,
    /// whose cancel handler is the single owner of `close(fd)`.
    private final class Waiter: @unchecked Sendable {
        let fd: Int32
        let readSource: DispatchSourceRead
        let timer: DispatchSourceTimer
        let output = OSAllocatedUnfairLock<Data?>(initialState: nil)

        init(fd: Int32, readSource: DispatchSourceRead, timer: DispatchSourceTimer) {
            self.fd = fd
            self.readSource = readSource
            self.timer = timer
        }
    }

    private struct HeldState: Sendable {
        var waiters: [UUID: Waiter] = [:]
        var stopped = false
    }

    private let url: URL
    private let handler: Handler
    private let onHangUp: @Sendable (UUID) -> Void
    private let queue = DispatchQueue(label: "agentnotch.hooks", qos: .userInitiated, attributes: .concurrent)
    private let held = OSAllocatedUnfairLock(initialState: HeldState())
    private var source: DispatchSourceRead?

    init(url: URL = HookSocket.defaultURL, handler: @escaping Handler, onHangUp: @escaping @Sendable (UUID) -> Void) {
        self.url = url
        self.handler = handler
        self.onHangUp = onHangUp
    }

    deinit { stop() }

    func start() throws {
        held.withLock { $0.stopped = false }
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
        let remaining = held.withLock { state -> [Waiter] in
            state.stopped = true
            let all = Array(state.waiters.values)
            state.waiters.removeAll()
            return all
        }
        for waiter in remaining {
            waiter.timer.cancel()
            waiter.readSource.cancel()
        }
    }

    /// Claims the waiter under lock and dispatches the reply write + close off the caller's thread.
    @discardableResult
    func answer(_ id: UUID, with output: Data) -> Bool {
        guard let waiter = held.withLock({ $0.waiters.removeValue(forKey: id) }) else { return false }
        waiter.output.withLock { $0 = output }
        waiter.timer.cancel()
        waiter.readSource.cancel()
        return true
    }

    private func serve(_ fd: Int32) {
        // Accepted sockets inherit the listener's O_NONBLOCK; request reads block with SO_RCVTIMEO.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        HookSocket.setNoSigPipe(fd)
        HookSocket.setTimeout(fd, SO_SNDTIMEO, seconds: 1)
        HookSocket.setTimeout(fd, SO_RCVTIMEO, seconds: 2)
        guard let request = HookSocket.readRequest(from: fd) else {
            close(fd)
            return
        }
        let (response, publish) = handler(request)
        switch response {
        case let .reply(output):
            HookSocket.writeAll(output, to: fd)
            close(fd)
            publish()
        case let .hold(id):
            hold(id, fd: fd, publish: publish)
        }
    }

    private func hold(_ id: UUID, fd: Int32, publish: @Sendable () -> Void) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let waiter = Waiter(fd: fd, readSource: readSource, timer: timer)

        readSource.setCancelHandler {
            if let reply = waiter.output.withLock({ $0 }) {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
                HookSocket.writeAll(reply, to: fd)
                shutdown(fd, SHUT_RDWR)
            }
            close(fd)
        }
        readSource.setEventHandler { [weak self] in
            var byte: UInt8 = 0
            let count = Darwin.read(fd, &byte, 1)
            if count < 0, errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR { return }
            self?.expire(id)
        }
        timer.schedule(deadline: .now() + .seconds(HookRequest.answerTimeoutSeconds + 5), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.expire(id)
        }

        let registered = held.withLock { state -> Bool in
            guard !state.stopped else { return false }
            state.waiters[id] = waiter
            return true
        }
        guard registered else {
            timer.cancel()
            readSource.cancel()
            // Never resumed: cancel handlers do not fire until resume.
            timer.resume()
            readSource.resume()
            return
        }
        readSource.resume()
        timer.resume()
        publish()
    }

    private func expire(_ id: UUID) {
        guard let waiter = held.withLock({ $0.waiters.removeValue(forKey: id) }) else { return }
        waiter.timer.cancel()
        waiter.readSource.cancel()
        onHangUp(id)
    }
}
