import Foundation
import Sparkle
import SwiftUI
import Testing
@testable import AgentsNotch

private func session(_ id: String, _ state: AgentState = .running, provider: AgentProvider = .codex,
                     parent: String? = nil, cwd: String? = nil) -> AgentSession {
    var session = AgentSession(event: AgentEvent(sessionId: id, provider: provider, state: state, activity: "", cwd: cwd))
    session.parentSessionId = parent
    return session
}

struct PresentationTests {
    @Test func linkedWorktreesAreNamedAfterTheirRepository() throws {
        let checkout = try LinkedGitWorktree.make()
        defer { try? FileManager.default.removeItem(at: checkout.root) }
        #expect(ProjectIdentity.name(of: checkout.worktree.path) == checkout.repositoryName)
    }

    @Test func onlyTerminalTTYPathsReachAppleScript() {
        let origin = { (tty: String) in AgentOrigin(bundleIdentifier: "com.apple.Terminal", tty: tty) }
        #expect(OpenDestination.terminalFocusScript(origin("/dev/ttys004"))?.contains("/dev/ttys004") == true)
        #expect(OpenDestination.terminalFocusScript(origin("/dev/ttys004\" & do shell script \"x")) == nil)
    }

    @Test func paneFocusCommandsValidateTmuxWezTermAndKitty() {
        let tmux = OpenDestination.paneFocusCommand(AgentOrigin(tmuxPane: "%12", tmuxSocket: "/tmp/tmux-501/default"))
        #expect(tmux?.executable == "tmux")
        #expect(tmux?.arguments == ["-S", "/tmp/tmux-501/default", "select-window", "-t", "%12", ";", "select-pane", "-t", "%12"])
        #expect(OpenDestination.paneFocusCommand(AgentOrigin(tmuxPane: "%12; rm -rf /")) == nil)

        let wez = OpenDestination.paneFocusCommand(AgentOrigin(terminalProgram: "WezTerm", terminalSessionIdentifier: "42"))
        #expect(wez?.executable == "wezterm")
        #expect(wez?.arguments == ["cli", "activate-pane", "--pane-id", "42"])
        #expect(OpenDestination.paneFocusCommand(AgentOrigin(terminalProgram: "WezTerm", terminalSessionIdentifier: "42;id")) == nil)

        let kitty = OpenDestination.paneFocusCommand(AgentOrigin(
            terminalProgram: "kitty", terminalSessionIdentifier: "7", kittyListenOn: "unix:/tmp/kitty-1"
        ))
        #expect(kitty?.executable == "kitty")
        #expect(kitty?.arguments == ["@", "--to", "unix:/tmp/kitty-1", "focus-window", "--match", "id:7"])
    }

    @Test func codexThreadsOpenOnlyForOfficialRootsOrSubagents() {
        var root = session("codex:abc-123")
        #expect(OpenDestination.codexThreadURL(for: root) == nil)
        root.officialTitle = true
        #expect(OpenDestination.codexThreadURL(for: root)?.absoluteString == "codex://threads/abc-123")
        let child = session("codex:abc-123:agent", parent: "codex:abc-123")
        #expect(OpenDestination.codexThreadURL(for: child)?.absoluteString == "codex://threads/abc-123")
    }

    @Test func archivesAreAttributedToTheirReleaseChannel() throws {
        let url = { (tag: String) in try #require(URL(string: "https://github.com/o/r/releases/download/\(tag)/App.zip")) }
        #expect(UpdateChannel(archive: try url("v1.2.0")) == .stable)
        #expect(UpdateChannel(archive: try url("stable-preview")) == .stable)
        #expect(UpdateChannel(archive: try url("nightly")) == .nightly)
        #expect(UpdateChannel(archive: try url("nightly-preview")) == .nightly)
        #expect(UpdateChannel(archive: try url("other")) == nil)
    }

    @Test @MainActor func previewBuildsSwitchBetweenStableAndNightlyPreviewFeeds() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let nightlyPreview = UpdateService(defaults: defaults, isPreview: true,
                                           defaultFeedURL: UpdateChannel.nightly.feedURL(preview: true))
        #expect(nightlyPreview.isPreview)
        #expect(nightlyPreview.channel == .nightly)
        #expect(nightlyPreview.feedURL?.hasSuffix("/nightly-preview/appcast.xml") == true)

        nightlyPreview.selectChannel(.stable)
        #expect(nightlyPreview.channel == .stable)
        #expect(nightlyPreview.feedURL?.hasSuffix("/stable-preview/appcast.xml") == true)

        let signed = UpdateService(defaults: defaults, isPreview: false, defaultFeedURL: nil)
        #expect(!signed.isPreview)
        #expect(signed.channel == .stable)
        #expect(signed.feedURL == nil)
        signed.selectChannel(.nightly)
        #expect(signed.feedURL?.hasSuffix("/nightly/appcast.xml") == true)
    }

    @Test func toolStartsFoldIntoTheirFinish() {
        let start = Date(timeIntervalSince1970: 0)
        let events = [
            AgentEvent(sessionId: "s", provider: .codex, hook: .postToolUse, state: .running, activity: "Ran command",
                       timestamp: start.addingTimeInterval(4), tool: "Bash"),
            AgentEvent(sessionId: "s", provider: .codex, hook: .preToolUse, state: .executingTool, activity: "Running command",
                       timestamp: start, tool: "Bash"),
        ]
        let rows = ActivityDetailView.timeline(events)
        #expect(rows.map(\.event.activity) == ["Ran command"])
        #expect(rows.first?.duration == 4)
    }

    @Test func querySectionsKeepRootsForContextAndGroupByProject() {
        let groups = [
            SessionGroup(members: [session("a", cwd: "/r/one"), session("a1", .waitingForUser, parent: "a")]),
            SessionGroup(members: [session("b", .completed, cwd: "/r/two")]),
        ]
        let attention = ActivityQuery(status: .attention).sections(groups)
        #expect(attention.map(\.id) == ["/r/one"])
        #expect(attention.first?.groups.first?.members.map(\.id) == ["a", "a1"])
        #expect(ActivityQuery(project: "/r/two").sections(groups).flatMap(\.groups).map(\.id) == ["b"])
    }

    @Test func concurrentCallsToTheSameToolUseTheirOwnDurations() {
        func tool(_ id: String, _ hook: HookEventName, _ time: TimeInterval) -> AgentEvent {
            AgentEvent(sessionId: "s", provider: .codex, hook: hook, state: .running, activity: "",
                       timestamp: Date(timeIntervalSince1970: time), tool: "Bash", toolCallID: id)
        }
        let rows = ActivityDetailView.timeline([tool("b", .postToolUse, 14), tool("a", .postToolUseFailure, 11),
                                                tool("b", .preToolUse, 6), tool("a", .preToolUse, 1)])
        #expect(rows.map(\.event.toolCallID) == ["b", "a"])
        #expect(rows.map(\.duration) == [8, 10])
    }

    @Test @MainActor func onlyAnExplicitInstallSurvivesAnAutomaticUpdateOptOut() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let service = UpdateService(defaults: defaults)
        defaults.set(true, forKey: AppPreferences.Key.automaticallyCheckForUpdates)
        defaults.set(true, forKey: AppPreferences.Key.automaticallyInstallUpdates)
        var choices: [SPUUserUpdateChoice] = []
        service.offer(version: "2") { choices.append($0) }
        defaults.set(false, forKey: AppPreferences.Key.automaticallyInstallUpdates)
        service.showReady { choices.append($0) }
        #expect(choices == [.install, .skip])

        choices.removeAll()
        service.offer(version: "2") { choices.append($0) }
        service.download()
        service.showReady { choices.append($0) }
        #expect(choices == [.install, .install])
    }

    @Test @MainActor func hideInFullscreenOmitsFullScreenAuxiliary() {
        #expect(NotchPanelController.collectionBehavior(hideInFullscreen: false).contains(.fullScreenAuxiliary))
        #expect(!NotchPanelController.collectionBehavior(hideInFullscreen: true).contains(.fullScreenAuxiliary))
    }

    @Test @MainActor func notchPanelInstallsHostingViewOnInit() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: AppPreferences.Key.notchEnabled)
        defaults.set(true, forKey: AppPreferences.Key.showVirtualNotch)

        let controller = NotchPanelController(runtime: AppRuntime(), defaults: defaults)
        #expect(controller.window?.contentView is NSHostingView<NotchRootView>)
    }

    @Test func longTaskCompletionNotificationsFilterShortAndChildSessions() {
        let start = Date(timeIntervalSince1970: 1_000)
        var long = AgentSession(event: AgentEvent(sessionId: "codex:1", provider: .codex, state: .running, activity: "", timestamp: start))
        long.complete(as: .completed, at: start.addingTimeInterval(65))
        #expect(Notifications.shouldNotifyCompletion(long))

        var short = AgentSession(event: AgentEvent(sessionId: "codex:2", provider: .codex, state: .running, activity: "", timestamp: start))
        short.complete(as: .completed, at: start.addingTimeInterval(15))
        #expect(!Notifications.shouldNotifyCompletion(short))

        var child = long
        child.parentSessionId = "codex:0"
        #expect(!Notifications.shouldNotifyCompletion(child))

        long.apply(AgentEvent(sessionId: long.id, provider: .codex, hook: .userPromptSubmit, state: .thinking,
                              activity: "Follow up", timestamp: start.addingTimeInterval(600)))
        long.complete(at: start.addingTimeInterval(603))
        #expect(!Notifications.shouldNotifyCompletion(long))
    }

    @Test func notificationActionsOnlyTargetTheCurrentPermission() {
        var waiting = session("s", .waitingForUser)
        let first = PendingReply(title: "First", kind: .permission(detail: "ls"))
        let second = PendingReply(title: "Second", kind: .permission(detail: "pwd"))
        waiting.pendingReplies = [first, second]
        #expect(waiting.permissionReplyID == second.id)
        waiting.pendingReplies.append(PendingReply(title: "Plan", kind: .plan(nil)))
        #expect(waiting.permissionReplyID == nil)
        waiting.pendingReplies = [first]
        #expect(waiting.permissionReplyID == first.id)
        waiting.complete(at: .now)
        #expect(waiting.permissionReplyID == nil)
    }

    @Test func promptCountdownFormatsAndClampsAtZero() {
        let start = Date(timeIntervalSince1970: 1_000)
        #expect(PromptCountdown.remainingSeconds(since: start, at: start.addingTimeInterval(5), budget: 110) == 105)
        #expect(PromptCountdown.remainingSeconds(since: start, at: start.addingTimeInterval(200), budget: 110) == 0)
        #expect(PromptCountdown.formatted(105) == "1:45")
        #expect(PromptCountdown.formatted(19) == "19s")
    }

    @Test func markdownSummaryIncludesDurationPlanAndFiles() {
        let start = Date(timeIntervalSince1970: 1_000)
        var item = AgentSession(event: AgentEvent(
            sessionId: "claude-code:1", provider: .claudeCode, state: .running, activity: "Updated tests",
            timestamp: start, task: "Fix login", cwd: "/tmp/repo", file: "/tmp/repo/Auth.swift"
        ))
        item.plan = AgentPlan(steps: [
            AgentStep(id: "1", title: "Write tests", status: .completed),
            AgentStep(id: "2", title: "Ship fix", status: .pending),
        ], updatedAt: start.addingTimeInterval(30))
        item.complete(as: .completed, at: start.addingTimeInterval(90))
        let markdown = ActivityDetailView.markdownSummary(for: item)
        #expect(markdown.contains("## Fix login"))
        #expect(markdown.contains("Claude · Completed · repo · Ran 1m 30s"))
        #expect(markdown.contains("- [x] Write tests"))
        #expect(markdown.contains("- `/tmp/repo/Auth.swift`"))
    }
}
