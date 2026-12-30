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

    /// Minimum interval between `.connected(lastEvent:)` timestamp updates while already connected.
    static let connectedUpdateInterval: TimeInterval = 20

    private(set) var status: [AgentProvider: Status] = [:]
    private(set) var busy: Set<AgentProvider> = []
    private(set) var testResults: [AgentProvider: TestResult] = [:]
    /// Cached providers whose config directories exist on this Mac, refreshed off `@MainActor`.
    private(set) var detected: [AgentProvider] = []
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
        detected.filter { !status(of: $0).isInstalled }
    }

    /// Scans provider config directories off `@MainActor` and updates `detected` only if changed.
    func refreshDetected() async {
        let installer = self.installer
        let found = await Task.detached(priority: .utility) {
            installer.detectedProviders()
        }.value
        if detected != found { detected = found }
    }

    /// Promotes an installed provider to connected once a real event arrives. A clean read of
    /// an event whose payload was unreadable before clears that report; unknown events stay.
    /// Once already connected, timestamp updates are throttled to avoid per-hook observation churn.
    func noteEvent(from provider: AgentProvider, hook: HookEventName?, now: Date = Date()) {
        var clearedUnrecognized = false
        if let hook, let report = unrecognized[provider], report.problem == .unreadablePayload,
           report.event.flatMap(HookEventName.init(alias:)) == hook {
            unrecognized[provider] = nil
            clearedUnrecognized = true
        }
        switch status(of: provider) {
        case .notInstalled, .failed:
            return
        case .awaitingEvent:
            status[provider] = .connected(lastEvent: now)
        case let .connected(lastEvent):
            if clearedUnrecognized || now.timeIntervalSince(lastEvent) >= Self.connectedUpdateInterval {
                status[provider] = .connected(lastEvent: now)
            }
        }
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
        await refreshDetected()
        var relayError: Error?
        if !detected.isEmpty {
            do { try await installer.prepareRelay() }
            catch { relayError = error }
        }
        for provider in AgentProvider.allCases {
            await run(provider) { installer in
                if let relayError {
                    let installed = try await Task.detached(priority: .utility) {
                        try installer.isInstalled(provider)
                    }.value
                    if installed { throw relayError }
                    return false
                }
                return try await installer.refresh(provider, answering: answering, syncRelay: false)
            }
        }
    }

    /// Installs on the user's request; success clears the provider's drift report.
    func install(_ provider: AgentProvider, answering: Bool) async {
        testResults[provider] = nil
        if await run(provider, { try await $0.install(provider, answering: answering); return true }) {
            clearUnrecognized(provider)
        }
        await refreshDetected()
    }

    /// Installs every detected provider that is not yet installed.
    func installDetected(answering: Bool) async {
        if detected.isEmpty { await refreshDetected() }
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
        await refreshDetected()
    }

    /// Checks the installed relay without counting the probe as a provider event.
    func test(_ provider: AgentProvider) async {
        busy.insert(provider)
        defer { busy.remove(provider) }
        let relay = installer.relay
        let result = await Task.detached(priority: .userInitiated) {
            Self.runRelayTest(relay: relay, provider: provider)
        }.value
        testResults[provider] = result
    }

    nonisolated static func runRelayTest(relay: URL, provider: AgentProvider, socket: URL = HookSocket.defaultURL) -> TestResult {
        guard FileManager.default.isExecutableFile(atPath: relay.path) else {
            return .failed("Relay binary is missing or not executable.")
        }
        let process = Process()
        process.executableURL = relay
        process.arguments = ["--provider", provider.rawValue, "--event", HookRequest.probeEvent, "--socket", socket.path]
        let output = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let stdout = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                return .failed("Relay exited with status \(process.terminationStatus).")
            }
            guard stdout == HookRequest.probeResponse else {
                return .failed("The relay ran, but Agent Notch did not acknowledge the test.")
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
