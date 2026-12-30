import Foundation
import os

/// Shares a single load between asynchronous startup and a possible synchronous quit.
final class HistoryLoad: Sendable {
    typealias Outcome = Result<(sessions: [AgentSession], notice: String?), Error>
    private let history: SessionHistory
    private let result = OSAllocatedUnfairLock<Outcome?>(initialState: nil)

    init(_ history: SessionHistory) { self.history = history }

    func resolve() -> Outcome {
        result.withLock { cached in
            if let cached { return cached }
            let loaded = Result { try history.load() }
            cached = loaded
            return loaded
        }
    }
}

/// Accumulates edits for a bounded interval, with only one transaction in flight.
@MainActor
final class HistoryWriter {
    private let store: SessionStore
    private let history: SessionHistory
    private let interval: Duration
    private let queue = DispatchQueue(label: "agentnotch.history", qos: .utility)
    private var timer: Task<Void, Never>?
    private var writing: PersistenceDelta?
    var report: (String?) -> Void = { _ in }

    init(store: SessionStore, history: SessionHistory, interval: Duration) {
        self.store = store
        self.history = history
        self.interval = interval
    }

    /// Subsequent edits join the first edit's deadline. A terminal event or deletion flushes immediately.
    func schedule() {
        guard writing == nil, store.hasPendingPersistenceDelta else { return }
        if store.consumeImmediateFlush() {
            timer?.cancel()
            flush()
        } else if timer == nil {
            timer = Task { [weak self, interval] in
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                self?.flush()
            }
        }
    }

    private func flush() {
        timer = nil
        let delta = store.consumePersistenceDelta()
        writing = delta
        queue.async { [weak self, history] in
            let result = Result { try history.apply(upserts: delta.upserts, deletions: delta.deletions) }
            DispatchQueue.main.async { self?.finish(result) }
        }
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let writing else { return }
        self.writing = nil
        switch result {
        case .success:
            report(nil)
        case let .failure(error):
            store.retryPersistence(writing)
            report("Could not save session history: \(error.localizedDescription)")
        }
        schedule()
    }

    /// The main-queue completion of an outstanding write may never run during termination.
    /// Reapply those IDs using their latest values after the outstanding transaction finishes.
    func stop() {
        timer?.cancel()
        timer = nil
        if let writing { store.retryPersistence(writing) }
        writing = nil
        let delta = store.consumePersistenceDelta()
        guard !delta.isEmpty else { return }
        do {
            try queue.sync { try history.apply(upserts: delta.upserts, deletions: delta.deletions) }
        } catch {
            store.retryPersistence(delta)
            report("Could not save session history: \(error.localizedDescription)")
        }
    }
}
