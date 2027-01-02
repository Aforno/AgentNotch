import Foundation
import Observation
import Sparkle

/// Which GitHub release feed Sparkle checks. Signed and unsigned preview builds
/// each have their own Stable and Nightly feeds so Sparkle keys never cross tracks.
enum UpdateChannel: String, CaseIterable, Identifiable {
    case stable, nightly

    static let releases = URL(string: "https://github.com/Aforno/AgentNotch/releases")

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    /// Feed override for Sparkle; nil keeps the Info.plist feed on signed Stable builds.
    func feedURL(preview: Bool) -> String? {
        switch (self, preview) {
        case (.stable, false): nil
        case (.nightly, false): "https://github.com/Aforno/AgentNotch/releases/download/nightly/appcast.xml"
        case (.stable, true): "https://github.com/Aforno/AgentNotch/releases/download/stable-preview/appcast.xml"
        case (.nightly, true): "https://github.com/Aforno/AgentNotch/releases/download/nightly-preview/appcast.xml"
        }
    }

    func releasePage(preview: Bool) -> URL? {
        switch (self, preview) {
        case (.stable, false): Self.releases?.appendingPathComponent("latest")
        case (.nightly, false): Self.releases?.appendingPathComponent("tag/nightly")
        case (.stable, true): Self.releases?.appendingPathComponent("tag/stable-preview")
        case (.nightly, true): Self.releases?.appendingPathComponent("tag/nightly-preview")
        }
    }

    /// The channel an archive URL was published to, so a staged download from another channel is discarded.
    init?(archive: URL) {
        let release = archive.deletingLastPathComponent()
        guard release.deletingLastPathComponent().lastPathComponent == "download" else { return nil }
        switch release.lastPathComponent {
        case "nightly", "nightly-preview": self = .nightly
        case "stable-preview": self = .stable
        case let tag where tag.hasPrefix("v"): self = .stable
        default: return nil
        }
    }
}

/// Where an update stands. Offers carry Sparkle's reply, so acting on one is always possible.
enum UpdateState {
    case idle
    case checking
    case upToDate
    /// This build is newer than the newest stable release; the next update comes from Stable.
    case aheadOfStable
    case available(version: String, notes: String?, reply: (SPUUserUpdateChoice) -> Void)
    case downloading(version: String, progress: Double)
    case ready(version: String, reply: (SPUUserUpdateChoice) -> Void)
    case installing
    case failed(String)
    /// Source and manual builds update by hand.
    case unavailable(String)
}

/// Drives Sparkle headlessly: it is the user driver, so Settings shows `state` instead of Sparkle windows.
@Observable
@MainActor
final class UpdateService: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    private(set) var state = UpdateState.idle
    private(set) var channel: UpdateChannel
    let isPreview: Bool
    /// Shows Settings so a user-initiated check has a visible result.
    @ObservationIgnored var presentStatus: () -> Void = {}
    @ObservationIgnored private var updater: SPUUpdater?
    @ObservationIgnored private var cancelDownload: (() -> Void)?
    @ObservationIgnored private var bytes: (expected: UInt64, received: UInt64) = (0, 0)
    @ObservationIgnored private var installRequested = false
    /// A channel switch waits for Sparkle's current session to end, then checks the new feed.
    @ObservationIgnored private var recheckPending = false
    private let bundle = Bundle.main
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, isPreview: Bool? = nil, defaultFeedURL: String? = nil) {
        self.defaults = defaults
        let bundledFeed = defaultFeedURL ?? (bundle.object(forInfoDictionaryKey: "SUFeedURL") as? String)
        let preview = isPreview
            ?? (bundle.object(forInfoDictionaryKey: "SUVerifyUpdateBeforeExtraction") as? Bool == true
                || bundledFeed?.contains("-preview/") == true)
        self.isPreview = preview
        if let saved = defaults.string(forKey: AppPreferences.Key.updateChannel),
           let parsed = UpdateChannel(rawValue: saved) {
            channel = parsed
        } else if bundledFeed == UpdateChannel.nightly.feedURL(preview: true) {
            channel = .nightly
        } else {
            channel = .stable
        }
        super.init()
    }

    var currentVersion: String { bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0" }
    var feedURL: String? { channel.feedURL(preview: isPreview) }
    var releasePage: URL? { channel.releasePage(preview: isPreview) }
    var stableReleasePage: URL? { UpdateChannel.stable.releasePage(preview: isPreview) }

    func selectChannel(_ next: UpdateChannel) {
        guard next != channel else { return }
        channel = next
        defaults.set(next.rawValue, forKey: AppPreferences.Key.updateChannel)
        channelChanged()
    }

    private var autoInstall: Bool {
        defaults.bool(forKey: AppPreferences.Key.automaticallyCheckForUpdates)
            && defaults.bool(forKey: AppPreferences.Key.automaticallyInstallUpdates)
    }

    private var unavailableReason: String? {
        let manual = "Source builds update manually. Rebuild from source or download the latest release."
        guard bundle.bundleIdentifier == "com.afonsoferreira.AgentNotch", bundle.bundlePath.hasSuffix(".app") else { return manual }
        if bundle.object(forInfoDictionaryKey: "AgentNotchManualUpdates") as? Bool == true {
            return "This beta updates manually. Download the latest release and replace the app in Applications."
        }
        let sparkle = bundle.privateFrameworksPath.map { "\($0)/Sparkle.framework" } ?? ""
        guard bundle.object(forInfoDictionaryKey: "SUFeedURL") is String,
              bundle.object(forInfoDictionaryKey: "SUPublicEDKey") is String,
              FileManager.default.fileExists(atPath: sparkle) else { return manual }
        return nil
    }

    func start() {
        guard updater == nil else { return }
        if let unavailableReason { return state = .unavailable(unavailableReason) }
        let updater = SPUUpdater(hostBundle: bundle, applicationBundle: bundle, userDriver: self, delegate: self)
        // Downloads stay manual so a channel switch can cancel them.
        updater.automaticallyDownloadsUpdates = false
        updater.sendsSystemProfile = false
        do {
            try updater.start()
            self.updater = updater
            preferencesChanged()
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Applies the automatic check and install preferences.
    func preferencesChanged() {
        guard let updater else { return }
        updater.automaticallyChecksForUpdates = defaults.bool(forKey: AppPreferences.Key.automaticallyCheckForUpdates)
        if autoInstall {
            beginDownload()
            install()
        }
        if updater.automaticallyChecksForUpdates, !updater.sessionInProgress { updater.checkForUpdatesInBackground() }
    }

    /// Drops any offer from the old feed, then checks the new one once Sparkle is idle.
    func channelChanged() {
        guard updater != nil else { return }
        recheckPending = true
        cancelDownload?()
        cancelDownload = nil
        switch state {
        case let .available(_, _, reply): reply(.dismiss)
        // Skipping a prepared installation also cancels Sparkle's install-on-quit.
        case let .ready(_, reply): reply(.skip)
        default: break
        }
        installRequested = false
        state = .checking
        recheckIfPending()
    }

    func check() {
        presentStatus()
        start()
        guard let updater, !recheckPending else { return }
        updater.checkForUpdates()
    }

    /// One click authorizes both the download and the relaunch.
    func download() {
        guard case .available = state else { return }
        installRequested = true
        beginDownload()
    }

    private func beginDownload() {
        guard case let .available(version, _, reply) = state else { return }
        state = .downloading(version: version, progress: 0)
        reply(.install)
    }

    func install() {
        guard case let .ready(_, reply) = state else { return }
        state = .installing
        reply(.install)
    }

    private func recheckIfPending() {
        guard recheckPending, let updater, !updater.sessionInProgress else { return }
        recheckPending = false
        updater.checkForUpdates()
    }

    private func fail(_ message: String) {
        installRequested = false
        if case .unavailable = state { return }
        state = .failed(message)
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func feedURLString(for _: SPUUpdater) -> String? {
        MainActor.assumeIsolated { feedURL }
    }

    nonisolated func updater(_: SPUUpdater, didFinishUpdateCycleFor _: SPUUpdateCheck, error _: (any Error)?) {
        MainActor.assumeIsolated { recheckIfPending() }
    }

    // MARK: SPUUserDriver

    func show(_: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(
            automaticUpdateChecks: defaults.bool(forKey: AppPreferences.Key.automaticallyCheckForUpdates),
            sendSystemProfile: false
        ))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        if recheckPending { return cancellation() }
        state = .checking
    }

    func showUpdateFound(with item: SUAppcastItem, state sparkle: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        // Sparkle can resume an archive staged from another channel before it reads the selected feed.
        if let staged = item.fileURL.flatMap(UpdateChannel.init(archive:)), staged != channel { recheckPending = true }
        if recheckPending { return reply(sparkle.stage == .notDownloaded ? .dismiss : .skip) }
        if item.isInformationOnlyUpdate {
            reply(.dismiss)
            return fail("This update cannot be installed from inside Agent Notch.")
        }
        if sparkle.stage == .installing {
            state = .ready(version: item.displayVersionString, reply: reply)
            if autoInstall { install() }
            return
        }
        offer(version: item.displayVersionString, notes: item.itemDescription?.nonEmpty, reply: reply)
    }

    /// Keep a manual offer available or start the download authorized by preferences.
    func offer(version: String, notes: String? = nil, reply: @escaping (SPUUserUpdateChoice) -> Void) {
        state = .available(version: version, notes: notes, reply: reply)
        if autoInstall { beginDownload() }
    }

    func showUpdateReleaseNotes(with _: SPUDownloadData) {}

    func showUpdateReleaseNotesFailedToDownloadWithError(_: any Error) {}

    /// "No update" is not always "latest": an update may exist but not fit this Mac.
    func showUpdateNotFoundWithError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        let error = error as NSError
        let reason = (error.userInfo[SPUNoUpdateFoundReasonKey] as? NSNumber).flatMap { SPUNoUpdateFoundReason(rawValue: $0.int32Value) }
        switch reason {
        case .onLatestVersion: state = .upToDate
        case .onNewerThanLatestVersion: state = channel == .stable ? .aheadOfStable : .upToDate
        default: fail(error.localizedRecoverySuggestion?.nonEmpty ?? error.localizedDescription)
        }
        acknowledgement()
    }

    func showUpdaterError(_ error: any Error, acknowledgement: @escaping () -> Void) {
        fail(error.localizedDescription)
        acknowledgement()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        bytes = (0, 0)
        cancelDownload = cancellation
        if recheckPending { cancellation() }
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) {
        bytes.expected = length
    }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        bytes.received += length
        guard bytes.expected > 0, case let .downloading(version, _) = state else { return }
        state = .downloading(version: version, progress: min(1, Double(bytes.received) / Double(bytes.expected)))
    }

    func showDownloadDidStartExtractingUpdate() {
        cancelDownload = nil
    }

    func showExtractionReceivedProgress(_: Double) {}

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancelDownload = nil
        if recheckPending { return reply(.skip) }
        guard installRequested || autoInstall else {
            state = .idle
            return reply(.skip)
        }
        state = .installing
        reply(.install)
    }

    func showInstallingUpdate(withApplicationTerminated _: Bool, retryTerminatingApplication _: @escaping () -> Void) {}

    func showUpdateInstalledAndRelaunched(_: Bool, acknowledgement: @escaping () -> Void) {
        acknowledgement()
    }

    func showUpdateInFocus() {
        presentStatus()
    }

    func dismissUpdateInstallation() {
        cancelDownload = nil
        installRequested = false
        switch state {
        case .checking, .available, .downloading, .ready, .installing: state = .idle
        case .idle, .upToDate, .aheadOfStable, .failed, .unavailable: break
        }
    }
}
