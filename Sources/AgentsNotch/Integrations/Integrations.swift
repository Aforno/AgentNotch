import Foundation
import Observation

/// Install state of every provider's hooks, as shown in Setup and Settings.
@Observable
@MainActor
final class Integrations {
    enum Status: Equatable {
        case notInstalled
        case awaitingEvent
        case connected(lastEvent: Date)
        case failed(String)

        var isInstalled: Bool {
            switch self {
            case .awaitingEvent, .connected: true
            case .notInstalled, .failed: false
            }
        }
    }

    private(set) var status: [AgentProvider: Status] = [:]
    private(set) var busy: Set<AgentProvider> = []
    /// The latest hook each provider sent that Agent Notch could not read. Memory only:
    /// payloads can hold prompt text, so they are never written to disk.
    private(set) var unrecognized: [AgentProvider: UnrecognizedHook] = [:]
    @ObservationIgnored let installer: HookInstaller

    init(installer: HookInstaller = HookInstaller()) {
        self.installer = installer
    }

    func status(of provider: AgentProvider) -> Status { status[provider] ?? .notInstalled }

    /// Promotes an installed provider to connected once a real event arrives.
    func noteEvent(from provider: AgentProvider) {
        guard status(of: provider).isInstalled else { return }
        status[provider] = .connected(lastEvent: Date())
    }

    func noteUnrecognized(_ hook: UnrecognizedHook) {
        unrecognized[hook.provider] = hook
    }

    /// Rewrites installed hooks for the current relay and answer mode.
    func refreshAll(answering: Bool) async {
        for provider in AgentProvider.allCases {
            await run(provider) { try await $0.refresh(provider, answering: answering) }
        }
    }

    func install(_ provider: AgentProvider, answering: Bool) async {
        await run(provider) { try await $0.install(provider, answering: answering); return true }
    }

    func uninstall(_ provider: AgentProvider) async {
        await run(provider) { try await $0.uninstall(provider); return false }
    }

    private func run(_ provider: AgentProvider, _ work: (HookInstaller) async throws -> Bool) async {
        busy.insert(provider)
        defer { busy.remove(provider) }
        do {
            let installed = try await work(installer)
            switch (installed, status(of: provider)) {
            case (false, _):
                status[provider] = .notInstalled
                unrecognized[provider] = nil
            case (true, .connected): break
            case (true, _): status[provider] = .awaitingEvent
            }
        } catch {
            status[provider] = .failed(error.localizedDescription)
        }
    }
}
