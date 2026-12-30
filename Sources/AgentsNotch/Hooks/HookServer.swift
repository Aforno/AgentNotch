import AgentsNotchCore
import Darwin
import Foundation
import os

/// Accepts hook relays on `agent.sock`. Each connection carries one
/// `HookRequest`; the server answers immediately (closing before `publish`), or
/// holds the connection open via `DispatchSourceRead` until the user answers
/// or the relay hangs up.
/// Unchecked: start/stop own the source, ingress owns the arrival counters,
/// deadlines and ready list, and held protects waiter registration and shutdown.
final class HookServer: @unchecked Sendable {
    enum Response {
        case reply(Data)
        case hold(UUID)
    }

    /// For passive requests the handler prepares a cheap reply. Expensive mapping
    /// belongs in publish, which runs in accept order alongside interactive handlers.
    typealias Handler = @Sendable (HookRequest) -> (response: Response, publish: @Sendable () -> Void)

    private struct Answer: Sendable {
        let output: Data
        let completion: @Sendable (Bool) -> Void
    }

    /// Owned exclusively by `held`; `answer` is written before canceling `readSource`,
    /// whose cancel handler is the single owner of `close(fd)`.
    private final class Waiter: @unchecked Sendable {
        let readSource: DispatchSourceRead
        let timer: DispatchSourceTimer
        let answer = OSAllocatedUnfairLock<Answer?>(initialState: nil)

        init(readSource: DispatchSourceRead, timer: DispatchSourceTimer) {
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
    private let ingress = DispatchQueue(label: "agentnotch.hooks.ingress", qos: .userInitiated)
    private let mapping = DispatchQueue(label: "agentnotch.hooks.mapping", qos: .userInitiated)
    private let writes = DispatchGroup()
    private var accepted = 0
    private var next = 0
    private var deadlines: [Int: DispatchSourceTimer] = [:]
    private var ready: [Int: @Sendable () -> Void] = [:]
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
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: ingress)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            while case let client = accept(fd, nil, nil), client >= 0 {
                let ticket = accepted
                accepted += 1
                // SO_RCVTIMEO resets after each read. A trickling frame must not
                // stall later publications indefinitely, even across many reads.
                let timeout = DispatchSource.makeTimerSource(queue: ingress)
                timeout.schedule(deadline: .now() + .seconds(2))
                timeout.setEventHandler { shutdown(client, SHUT_RD) }
                deadlines[ticket] = timeout
                timeout.resume()
                queue.async { self.read(client, ticket: ticket) }
            }
        }
        source.setCancelHandler { [weak self] in
            withExtendedLifetime(listener) {}
            self?.flushReady()
        }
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

    /// At app shutdown, finish mapping every acknowledged hook and settle writes
    /// already claimed by the user. Do not wait on clients still sending input.
    func stopAndDrain() {
        stop()
        ingress.sync { flushReady() }
        mapping.sync {}
        // Never extend termination beyond the configured send timeout for a stalled reader.
        _ = writes.wait(timeout: .now() + .seconds(1))
    }

    /// The return value only indicates ownership of this waiter. Completion reports
    /// whether the entire answer was written, before the client observes EOF.
    @discardableResult
    func submitAnswer(_ id: UUID, with output: Data, completion: @escaping @Sendable (Bool) -> Void = { _ in }) -> Bool {
        guard let waiter = held.withLock({ state -> Waiter? in
            guard let waiter = state.waiters.removeValue(forKey: id) else { return nil }
            writes.enter()
            return waiter
        }) else {
            completion(false)
            return false
        }
        waiter.answer.withLock { $0 = Answer(output: output, completion: completion) }
        waiter.timer.cancel()
        waiter.readSource.cancel()
        return true
    }

    private func read(_ fd: Int32, ticket: Int) {
        // Accepted sockets inherit the listener's O_NONBLOCK; request reads block with SO_RCVTIMEO.
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        HookSocket.setNoSigPipe(fd)
        HookSocket.setTimeout(fd, SO_SNDTIMEO, seconds: 1)
        HookSocket.setTimeout(fd, SO_RCVTIMEO, seconds: 2)
        let request = HookSocket.readRequest(from: fd)
        ingress.async { [self] in
            // Cancel on the timer's own queue before the descriptor can be reused.
            deadlines.removeValue(forKey: ticket)?.cancel()
            guard !held.withLock({ $0.stopped }) else { close(fd); return }
            if let request, request.answer {
                // Interactive mapping must follow older passive events, including
                // assignment of missing timestamps. Never wait here for user input.
                ready[ticket] = { [self] in prepare(request, fd: fd)() }
            } else if let request {
                ready[ticket] = prepare(request, fd: fd)
            } else {
                close(fd)
                ready[ticket] = {}
            }
            while let publish = ready.removeValue(forKey: next) {
                mapping.async(execute: publish)
                next += 1
            }
        }
    }

    /// A large or fragmented frame may finish reading after a later frame.
    /// Acknowledge passive hooks now, then map them in the original order.
    private func prepare(_ request: HookRequest, fd: Int32) -> @Sendable () -> Void {
        let (response, publish) = handler(request)
        switch response {
        case let .reply(output):
            HookSocket.writeAll(output, to: fd)
            close(fd)
            return publish
        case let .hold(id):
            return { [self] in hold(id, fd: fd, publish: publish) }
        }
    }

    /// Skip unfinished input on shutdown so acknowledged frames behind it survive.
    private func flushReady() {
        for ticket in ready.keys.sorted() {
            if let publish = ready.removeValue(forKey: ticket) { mapping.async(execute: publish) }
        }
        next = accepted
    }

    private func hold(_ id: UUID, fd: Int32, publish: @Sendable () -> Void) {
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let readSource = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let waiter = Waiter(readSource: readSource, timer: timer)

        readSource.setCancelHandler { [writes] in
            if let reply = waiter.answer.withLock({ $0 }) {
                _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
                reply.completion(HookSocket.writeAll(reply.output, to: fd))
                shutdown(fd, SHUT_RDWR)
                writes.leave()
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
        // Even a peer that has already gone away must expire after publication.
        publish()
        readSource.resume()
        timer.resume()
    }

    private func expire(_ id: UUID) {
        guard let waiter = held.withLock({ $0.waiters.removeValue(forKey: id) }) else { return }
        waiter.timer.cancel()
        waiter.readSource.cancel()
        onHangUp(id)
    }
}

/// One FIFO for hook delivery, disconnects and write results. On quit the runtime
/// can drain queued callbacks synchronously before taking its persistence snapshot.
final class HookInbox: Sendable {
    typealias Action = @MainActor @Sendable () -> Void
    private let pending = OSAllocatedUnfairLock(initialState: [Action]())

    func post(_ action: @escaping Action) {
        let schedule = pending.withLock { actions in
            actions.append(action)
            return actions.count == 1
        }
        if schedule { DispatchQueue.main.async { self.drain() } }
    }

    @MainActor func drain() {
        let actions = pending.withLock { actions in
            defer { actions = [] }
            return actions
        }
        for action in actions { action() }
    }
}
