import Foundation

/// UserDefaults keys and their first-launch values.
enum AppPreferences {
    enum Key {
        static let activityDateFilter = "activityDateFilter"
        static let activityGrouped = "activityGrouped"
        static let activityProjectFilter = "activityProjectFilter"
        static let activityProviderFilter = "activityProviderFilter"
        static let activityStatusFilter = "activityStatusFilter"
        static let animationsEnabled = "animationsEnabled"
        static let answerFromNotchEnabled = "answerFromNotchEnabled"
        static let attentionNotificationSoundEnabled = "attentionNotificationSoundEnabled"
        static let attentionNotificationsEnabled = "attentionNotificationsEnabled"
        static let automaticallyCheckForUpdates = "automaticallyCheckForUpdates"
        static let automaticallyInstallUpdates = "automaticallyInstallUpdates"
        static let completionNotificationsEnabled = "completionNotificationsEnabled"
        static let displayPreference = "displayPreference"
        static let failureNotificationsEnabled = "failureNotificationsEnabled"
        static let globalActivityShortcut = "globalActivityShortcut"
        static let globalNotchShortcut = "globalNotchShortcut"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let hideInFullscreen = "hideInFullscreen"
        static let historyRetentionDays = "historyRetentionDays"
        static let notchEnabled = "notchEnabled"
        static let privacyModeEnabled = "privacyModeEnabled"
        static let showVirtualNotch = "showVirtualNotch"
        static let updateChannel = "updateChannel"
    }

    /// Only non-false defaults need registering.
    static func registerDefaults() {
        for key in [Key.activityProjectFilter, Key.activityProviderFilter] where UserDefaults.standard.string(forKey: key) == "all" {
            UserDefaults.standard.removeObject(forKey: key)
        }
        UserDefaults.standard.register(defaults: [
            Key.activityGrouped: true,
            Key.animationsEnabled: true,
            Key.automaticallyCheckForUpdates: true,
            Key.historyRetentionDays: 7,
            Key.notchEnabled: true,
        ])
    }
}
