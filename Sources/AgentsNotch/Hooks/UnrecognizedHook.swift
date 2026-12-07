import Foundation

/// A hook from a provider Agent Notch observes that it could not read. It usually
/// means the provider changed its hook format. Settings shows the latest one per
/// provider so its payload can go into a bug report and become a test fixture.
struct UnrecognizedHook: Sendable {
    enum Problem: Sendable {
        /// The event name is not one the mapper knows.
        case unknownEvent
        /// The JSON did not decode, e.g. its session id is missing or not a string.
        case unreadablePayload
    }

    var provider: AgentProvider
    /// The event name as the provider sent it, when there is one.
    var event: String?
    var problem: Problem
    var payload: Data
    var receivedAt = Date()

    var summary: String {
        switch problem {
        case .unknownEvent: "Unknown event \(event ?? "without a name")"
        case .unreadablePayload: event.map { "Couldn't read a \($0) payload" } ?? "Couldn't read a payload"
        }
    }
}
