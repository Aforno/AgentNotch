import Foundation

/// A held socket or child process must not occupy the cooperative thread
/// that the test needs in order to send its reply.
func blockingClient<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) -> Task<T, Error> {
    Task {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(with: Result { try operation() })
            }
        }
    }
}

/// Wait for a server or store transition, with a bound for missing events.
func next<T: Sendable>(from stream: AsyncStream<T>, timeout: Duration = .seconds(5)) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask {
            var iterator = stream.makeAsyncIterator()
            guard let value = await iterator.next() else { throw CancellationError() }
            return value
        }
        group.addTask {
            try await Task.sleep(for: timeout)
            throw CancellationError()
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw CancellationError() }
        return first
    }
}
