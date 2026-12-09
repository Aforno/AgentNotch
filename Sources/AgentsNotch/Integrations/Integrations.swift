import AgentsNotchCore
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

    enum TestResult: Equatable {
        case passed(Date)
        case failed(String)
    }

    private(set) var status: [AgentProvider: Status] = [:]
    private(set) var busy: Set<AgentProvider> = []
    private(set) var testResults: [AgentProvider: TestResult] = [:]
    /// The latest hook each provider sent that Agent Notch could not read. Memory only:
    /// payloads can hold prompt text, so they are never written to disk.
    private(set) var unrecognized: [AgentProvider: UnrecognizedHook] = [:]
    /// When the user last installed or removed each provider; older reports still in flight are dropped.
    @ObservationIgnored private var resetAt: [AgentProvider: Date] = [:]
    @ObservationIgnored let installer: HookInstaller

    init(installer: HookInstaller = HookInstaller()) {
        self.installer = installer
    }

    func status(of provider: AgentProvider) -> Status { status[provider] ?? .notInstalled }

    /// Providers whose config directories exist on this Mac and are not yet installed.
    var detectedUninstalled: [AgentProvider] {
        installer.detectedProviders().filter { !status(of: $0).isInstalled }
    }

    /// Promotes an installed provider to connected once a real event arrives. A clean read of
    /// an event whose payload was unreadable before clears that report; unknown events stay.
    func noteEvent(from provider: AgentProvider, hook: HookEventName?) {
        if let hook, let report = unrecognized[provider], report.problem == .unreadablePayload,
           report.event.flatMap(HookEventName.init(alias:)) == hook {
            unrecognized[provider] = nil
        }
        guard status(of: provider).isInstalled else { return }
        status[provider] = .connected(lastEvent: Date())
    }

    /// Records the latest unreadable hook for the provider's Settings row. Reports from before
    /// the user's last install or removal are dropped. Hooks from providers that are not
    /// installed still count: Grok compatibility callbacks and legacy Codex hooks arrive that way.
    func noteUnrecognized(_ hook: UnrecognizedHook) {
        if let reset = resetAt[hook.provider], hook.receivedAt < reset { return }
        unrecognized[hook.provider] = hook
    }

    /// Rewrites installed hooks for the current relay and answer mode.
    func refreshAll(answering: Bool) async {
        for provider in AgentProvider.allCases {
            await run(provider) { try await $0.refresh(provider, answering: answering) }
        }
    }

    /// Installs on the user's request; success clears the provider's drift report.
    func install(_ provider: AgentProvider, answering: Bool) async {
        testResults[provider] = nil
        if await run(provider, { try await $0.install(provider, answering: answering); return true }) {
            clearUnrecognized(provider)
        }
    }

    /// Installs every detected provider that is not yet installed.
    func installDetected(answering: Bool) async {
        for provider in detectedUninstalled {
            await install(provider, answering: answering)
        }
    }

    /// Removes on the user's request; success clears the provider's drift report.
    func uninstall(_ provider: AgentProvider) async {
        testResults[provider] = nil
        if await run(provider, { try await $0.uninstall(provider); return false }) {
            clearUnrecognized(provider)
        }
    }

    /// Runs the installed relay with a harmless unseen `SessionEnd` event to verify
    /// relay executability and round-trip socket health without creating a session.
    func test(_ provider: AgentProvider) async {
        busy.insert(provider)
        defer { busy.remove(provider) }
        let relay = installer.relay
        let result = await Task.detached(priority: .userInitiated) {
            Self.runRelayTest(relay: relay, provider: provider)
        }.value
        testResults[provider] = result
    }

    nonisolated static func runRelayTest(relay: URL, provider: AgentProvider) -> TestResult {
        guard FileManager.default.isExecutableFile(atPath: relay.path) else {
            return .failed("Relay binary is missing or not executable.")
        }
        let process = Process()
        process.executableURL = relay
        process.arguments = ["--provider", provider.rawValue, "--event", "SessionEnd"]
        let input = Pipe()
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let payload = Data(#"{"session_id":"agentnotch-self-test","hook_event_name":"SessionEnd"}"#.utf8)
            try input.fileHandleForWriting.write(contentsOf: payload)
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            let expected = HookRequest.passiveResponse(provider: provider.rawValue, event: "SessionEnd")
            guard process.terminationStatus == 0 else {
                return .failed("Relay exited with status \(process.terminationStatus).")
            }
            guard stdout == expected else {
                return .failed("Relay returned an unexpected response.")
            }
            return .passed(Date())
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    private func clearUnrecognized(_ provider: AgentProvider) {
        resetAt[provider] = Date()
        unrecognized[provider] = nil
    }

    /// Runs one installer action and updates the status. Returns false when it threw.
    @discardableResult
    private func run(_ provider: AgentProvider, _ work: (HookInstaller) async throws -> Bool) async -> Bool {
        busy.insert(provider)
        defer { busy.remove(provider) }
        do {
            let installed = try await work(installer)
            switch (installed, status(of: provider)) {
            case (false, _): status[provider] = .notInstalled
            case (true, .connected): break
            case (true, _): status[provider] = .awaitingEvent
            }
            return true
        } catch {
            status[provider] = .failed(error.localizedDescription)
            return false
        }
    }
}
