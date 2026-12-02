import Foundation

enum AppPreferences {
    enum Key {
        static let activityDateFilter = "activityDateFilter"
        static let activityGroupingMode = "activityGroupingMode"
        static let activityProjectFilter = "activityProjectFilter"
        static let activityProviderFilter = "activityProviderFilter"
        static let activityStatusFilter = "activityStatusFilter"
        static let animationsEnabled = "animationsEnabled"
        static let answerFromNotchEnabled = "answerFromNotchEnabled"
        static let attentionNotificationSoundEnabled = "attentionNotificationSoundEnabled"
        static let attentionNotificationsEnabled = "attentionNotificationsEnabled"
        static let automaticallyCheckForUpdates = "automaticallyCheckForUpdates"
        static let automaticallyInstallUpdates = "automaticallyInstallUpdates"
        static let debugMode = "debugMode"
        static let displayPreference = "displayPreference"
        static let failureNotificationsEnabled = "failureNotificationsEnabled"
        static let globalActivityShortcut = "globalActivityShortcut"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let historyRetentionDays = "historyRetentionDays"
        static let notchEnabled = "notchEnabled"
        static let privacyModeEnabled = "privacyModeEnabled"
        static let showVirtualNotch = "showVirtualNotch"
        static let updateChannel = "updateChannel"
    }

    static var registeredDefaults: [String: Any] {
        var values: [String: Any] = [
            Key.animationsEnabled: true,
            Key.answerFromNotchEnabled: false,
            Key.attentionNotificationSoundEnabled: false,
            Key.attentionNotificationsEnabled: false,
            Key.automaticallyCheckForUpdates: true,
            Key.automaticallyInstallUpdates: false,
            Key.displayPreference: DisplayPreference.primary.rawValue,
            Key.failureNotificationsEnabled: false,
            Key.globalActivityShortcut: GlobalActivityShortcut.off.rawValue,
            Key.hasCompletedOnboarding: false,
            Key.historyRetentionDays: SessionHistoryPolicy.maximumCompletedSessionRetentionDays,
            Key.notchEnabled: true,
            Key.privacyModeEnabled: false,
            Key.showVirtualNotch: false,
            Key.updateChannel: UpdateChannel.stable.rawValue,
        ]
        #if DEBUG
        values[Key.debugMode] = false
        #endif
        return values
    }

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: registeredDefaults)
        // Older builds offered a 30-day Activity Center filter; it became 7 days.
        if UserDefaults.standard.string(forKey: Key.activityDateFilter) == "thirtyDays" {
            UserDefaults.standard.set(ActivityDateFilter.sevenDays.rawValue, forKey: Key.activityDateFilter)
        }
    }
}
