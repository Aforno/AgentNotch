import AppKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
@testable import AgentsNotch

private func makeSession(
    _ id: String,
    _ state: AgentState = .running,
    provider: AgentProvider = .codex,
    parent: String? = nil,
    cwd: String? = nil,
    projectName: String? = nil,
    task: String? = nil,
    activity: String = "Working",
    updatedAt: Date = Date(timeIntervalSince1970: 10_000),
    isInternalHelper: Bool = false
) -> AgentSession {
    var session = AgentSession(event: AgentEvent(
        sessionId: id,
        provider: provider,
        state: state,
        activity: activity,
        timestamp: updatedAt,
        task: task,
        cwd: cwd
    ))
    session.parentSessionId = parent
    if let projectName { session.projectName = projectName }
    session.isInternalHelper = isInternalHelper
    return session
}

struct UIPerformanceTests {
    // MARK: - NotchPanelController pointer monitor policy, preference caching & hosting teardown

    @Test @MainActor func pointerMonitorPolicyRequiresEnabledSurfacePointerModeAndMultipleScreens() {
        #expect(!NotchPanelController.shouldMonitorPointer(isSurfaceEnabled: true, displayPreference: .primary, screenCount: 2))
        #expect(!NotchPanelController.shouldMonitorPointer(isSurfaceEnabled: true, displayPreference: .notch, screenCount: 2))
        #expect(!NotchPanelController.shouldMonitorPointer(isSurfaceEnabled: true, displayPreference: .pointer, screenCount: 1))
        #expect(!NotchPanelController.shouldMonitorPointer(isSurfaceEnabled: false, displayPreference: .pointer, screenCount: 2))
        #expect(NotchPanelController.shouldMonitorPointer(isSurfaceEnabled: true, displayPreference: .pointer, screenCount: 2))
    }

    @Test @MainActor func notchPanelTogglesPointerMonitorsAndHostingViewWithSurfaceState() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: AppPreferences.Key.notchEnabled)
        defaults.set(true, forKey: AppPreferences.Key.showVirtualNotch)
        defaults.set(DisplayPreference.primary.rawValue, forKey: AppPreferences.Key.displayPreference)

        var screenCount = 2
        let geometry = DisplayGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            notchWidth: 180,
            notchHeight: 32,
            hasPhysicalNotch: true
        )
        let runtime = AppRuntime()
        let controller = NotchPanelController(
            runtime: runtime,
            defaults: defaults,
            screenCountProvider: { screenCount },
            geometryProvider: { _ in geometry }
        )

        // Default `.primary` installs hosting view but zero mouseMoved monitors.
        #expect(controller.hasHostingView)
        #expect(!controller.hasPointerMonitors)
        #expect(controller.cachedDisplayPreference == .primary)
        #expect(!runtime.surfaceHidden)

        // Switching to `.pointer` on 2 displays installs monitors and updates cached preference.
        defaults.set(DisplayPreference.pointer.rawValue, forKey: AppPreferences.Key.displayPreference)
        controller.refresh()
        #expect(controller.cachedDisplayPreference == .pointer)
        #expect(controller.hasPointerMonitors)

        // Dropping to a single display removes mouseMoved monitors immediately.
        screenCount = 1
        controller.refresh()
        #expect(!controller.hasPointerMonitors)

        // Restoring 2 displays re-installs monitors.
        screenCount = 2
        controller.refresh()
        #expect(controller.hasPointerMonitors)

        // Disabling the notch surface detaches the hosting view and removes monitors.
        defaults.set(false, forKey: AppPreferences.Key.notchEnabled)
        controller.refresh()
        #expect(!controller.hasHostingView)
        #expect(controller.window?.contentView == nil)
        #expect(!controller.hasPointerMonitors)
        #expect(runtime.surfaceHidden)

        // Re-enabling recreates the hosting view lazily and restores pointer monitors.
        defaults.set(true, forKey: AppPreferences.Key.notchEnabled)
        controller.refresh()
        #expect(controller.hasHostingView)
        #expect(controller.window?.contentView is NSHostingView<NotchRootView>)
        #expect(controller.hasPointerMonitors)
        #expect(!runtime.surfaceHidden)
    }

    @Test @MainActor func notchPanelIgnoresUnrelatedUserDefaultsChangesAndCoalescesPointerMoves() throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: AppPreferences.Key.notchEnabled)
        defaults.set(true, forKey: AppPreferences.Key.showVirtualNotch)
        defaults.set(DisplayPreference.pointer.rawValue, forKey: AppPreferences.Key.displayPreference)

        var geometryLookups = 0
        var pointerLocation = NSPoint(x: 500, y: 500)
        var now: TimeInterval = 100.0
        let screenOne = DisplayGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            notchWidth: 180,
            notchHeight: 32,
            hasPhysicalNotch: true
        )
        let screenTwo = DisplayGeometry(
            screenFrame: CGRect(x: 1440, y: 0, width: 1440, height: 900),
            notchWidth: 180,
            notchHeight: 32,
            hasPhysicalNotch: false
        )

        let controller = NotchPanelController(
            runtime: AppRuntime(),
            defaults: defaults,
            screenCountProvider: { 2 },
            geometryProvider: { _ in
                geometryLookups += 1
                return screenOne.screenFrame.contains(pointerLocation) ? screenOne : screenTwo
            },
            mouseLocationProvider: { pointerLocation },
            clockProvider: { now }
        )
        #expect(geometryLookups == 1)

        // Unrelated UserDefaults keys must not trigger a panel refresh.
        defaults.set("unrelated", forKey: "someUnrelatedPreferenceKey")
        #expect(geometryLookups == 1)

        // First move inside screen 1 records timestamp; rapid move outside within throttle window is coalesced.
        controller.handlePointerMoved()
        #expect(geometryLookups == 1)

        pointerLocation = NSPoint(x: 1800, y: 400)
        now += 0.01
        controller.handlePointerMoved()
        #expect(geometryLookups == 1)

        // Once the coalesce interval passes, the next move immediately refreshes onto screen 2.
        now += NotchPanelController.pointerCheckInterval
        controller.handlePointerMoved()
        #expect(geometryLookups == 2)
    }

    @Test @MainActor func notchPanelAutoRefreshesWhenDisplayPreferenceChangesViaUserDefaults() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(true, forKey: AppPreferences.Key.notchEnabled)
        defaults.set(true, forKey: AppPreferences.Key.showVirtualNotch)
        defaults.set(DisplayPreference.primary.rawValue, forKey: AppPreferences.Key.displayPreference)

        let geometry = DisplayGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1440, height: 900),
            notchWidth: 180,
            notchHeight: 32,
            hasPhysicalNotch: true
        )
        let controller = NotchPanelController(
            runtime: AppRuntime(),
            defaults: defaults,
            screenCountProvider: { 2 },
            geometryProvider: { _ in geometry }
        )
        #expect(!controller.hasPointerMonitors)

        defaults.set(DisplayPreference.pointer.rawValue, forKey: AppPreferences.Key.displayPreference)
        // Drain main queue so NotificationCenter(queue: .main) observer runs.
        try await Task.sleep(for: .milliseconds(30))
        #expect(controller.cachedDisplayPreference == .pointer)
        #expect(controller.hasPointerMonitors)
    }

    @Test func shortCircuitSearchMatchesAcrossAllSessionFields() {
        var session = makeSession("s1", .running, provider: .claudeCode, cwd: "/repo/app", projectName: "App",
                                  task: "Refactor UI", activity: "Editing views")
        session.recentFiles = ["/repo/app/Sources/Main.swift"]
        session.events = [AgentEvent(sessionId: "s1", provider: .claudeCode, state: .running, activity: "Ran swift test")]
        session.plan = AgentPlan(title: "Perf Plan", steps: [AgentStep(id: "1", title: "Cap spinner fps", status: .inProgress)], updatedAt: .now)
        session.workflows = [AgentWorkflow(id: "w1", title: "Release flow", status: .running,
                                           steps: [AgentStep(id: "ws1", title: "Notarize DMG", status: .pending)], updatedAt: .now)]

        let needles = [
            "refactor", "editing", "app", "/repo", "claude", "main.swift",
            "swift test", "perf plan", "spinner fps", "release flow", "notarize",
        ]
        for needle in needles {
            #expect(ActivityQuery.matchesSearch(session, needle: needle))
        }
        #expect(!ActivityQuery.matchesSearch(session, needle: "nonexistent-needle-xyz"))
    }

    // MARK: - Spinner frame rate cap & sleep/occlusion pause

    @Test @MainActor func spinnerCapsFrameRateAndPausesOnSleepOrOcclusion() {
        let animation = Spinner.makeSpinAnimation()
        #expect(animation.preferredFrameRateRange == CAFrameRateRange(minimum: 15, maximum: 30, preferred: 24))

        let view = Spinner.RingView(frame: NSRect(x: 0, y: 0, width: 12, height: 12))
        view.configure(color: .systemBlue, animates: true)
        #expect(view.isAnimating)

        view.setScreenAsleep(true)
        #expect(!view.isAnimating)
        view.setScreenAsleep(false)
        #expect(view.isAnimating)

        view.setWindowOccluded(true)
        #expect(!view.isAnimating)
        view.setWindowOccluded(false)
        #expect(view.isAnimating)

        // Disabled animations stay paused even across wake/visibility transitions.
        view.configure(color: .systemBlue, animates: false)
        #expect(!view.isAnimating)
        view.setScreenAsleep(true)
        view.setScreenAsleep(false)
        view.setWindowOccluded(true)
        view.setWindowOccluded(false)
        #expect(!view.isAnimating)
    }

    // MARK: - AdaptiveElapsedSchedule boundaries

    @Test func adaptiveElapsedScheduleFiresOnlyAtUnitBoundaries() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)

        // Future timestamp (clock skew): wait until 1m after `since`.
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(-10)) == t0.addingTimeInterval(60))

        // Under 1 hour: next whole minute boundary.
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0) == t0.addingTimeInterval(60))
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(35)) == t0.addingTimeInterval(60))
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(60)) == t0.addingTimeInterval(120))
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(59 * 60)) == t0.addingTimeInterval(3_600))

        // Between 1 hour and 24 hours: next whole hour boundary.
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(3_600)) == t0.addingTimeInterval(7_200))
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(2 * 3_600 + 1_020)) == t0.addingTimeInterval(3 * 3_600))
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(23 * 3_600)) == t0.addingTimeInterval(86_400))

        // 24 hours and beyond: next whole day boundary.
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(86_400)) == t0.addingTimeInterval(2 * 86_400))
        #expect(AdaptiveElapsedSchedule.nextBoundary(since: t0, after: t0.addingTimeInterval(3 * 86_400 + 15_600))
            == t0.addingTimeInterval(4 * 86_400))

        // Entries sequence yields startDate first, then strictly increasing boundaries across minute -> hour -> day.
        let schedule = AdaptiveElapsedSchedule(since: t0)
        var iterator = schedule.entries(from: t0.addingTimeInterval(58 * 60 + 20), mode: .normal)
        let dates = (0..<5).compactMap { _ in iterator.next() }
        #expect(dates == [
            t0.addingTimeInterval(58 * 60 + 20),
            t0.addingTimeInterval(59 * 60),
            t0.addingTimeInterval(60 * 60),
            t0.addingTimeInterval(2 * 3_600),
            t0.addingTimeInterval(3 * 3_600),
        ])
    }

    // MARK: - ActivityFilters single-pass snapshot & two-level cache

    @Test @MainActor func activitySnapshotAndCacheAvoidRedundantPasses() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        let now = Date(timeIntervalSince1970: 1_700_050_000) // mid-day UTC
        let startOfDay = calendar.startOfDay(for: now)

        let rootA = makeSession("a", .running, provider: .codex, cwd: "/work/alpha", projectName: "alpha",
                                task: "Ship perf", updatedAt: startOfDay.addingTimeInterval(600))
        let childA = makeSession("a1", .waitingForUser, provider: .codex, parent: "a", cwd: "/work/alpha",
                                 activity: "Approve command", updatedAt: startOfDay.addingTimeInterval(700))
        let oldB = makeSession("b", .completed, provider: .claudeCode, cwd: "/other/alpha", projectName: "alpha",
                               task: "Old task", updatedAt: startOfDay.addingTimeInterval(-3_600))
        let helper = makeSession("h", .running, provider: .codex, cwd: "/work/alpha",
                                 updatedAt: startOfDay.addingTimeInterval(800), isInternalHelper: true)

        let rawGroups = [
            SessionGroup(members: [rootA, childA]),
            SessionGroup(members: [oldB]),
            SessionGroup(members: [helper]),
        ]

        let cache = ActivityCenterCache()
        let todayQuery = ActivityQuery(status: .attention, date: .today)
        let first = cache.snapshot(for: rawGroups, query: todayQuery, grouped: true, expanded: [], collapsedMatches: [],
                                   now: now, calendar: calendar)
        #expect(cache.groupsComputations == 1)
        #expect(cache.snapshotComputations == 1)

        // Single-pass counts reflect context-matching sessions (today, before status filter).
        #expect(first.activeCount == 2)
        #expect(first.attentionCount == 1)
        #expect(first.visibleSessionCount == 3)
        // Same-named projects are disambiguated by path.
        #expect(first.projects.count == 2)
        #expect(first.projects.allSatisfy { $0.title.contains("alpha —") })
        // Root `a` is kept for context while child `a1` is the preferred selection.
        #expect(first.rows.sessions.map(\.id) == ["a", "a1"])
        #expect(first.rows.preferredSelection(keeping: "a") == "a1")

        // Identical render inputs hit cache completely (0 additional passes).
        let second = cache.snapshot(for: rawGroups, query: todayQuery, grouped: true, expanded: [], collapsedMatches: [],
                                    now: now, calendar: calendar)
        #expect(cache.groupsComputations == 1)
        #expect(cache.snapshotComputations == 1)
        #expect(second.sessionIDs == first.sessionIDs)

        // Changing only the query (e.g. search keystroke) reuses cached groups/projects and runs 1 filter pass.
        let searchQuery = ActivityQuery(search: "approve")
        let searched = cache.snapshot(for: rawGroups, query: searchQuery, grouped: false, expanded: [], collapsedMatches: [],
                                      now: now, calendar: calendar)
        #expect(cache.groupsComputations == 1)
        #expect(cache.snapshotComputations == 2)
        #expect(searched.sessionIDs == ["a1"])

        // Passing a newly built groups array (store mutation) invalidates both cache levels.
        let mutatedGroups = [SessionGroup(members: [rootA, childA])]
        let afterMutation = cache.snapshot(for: mutatedGroups, query: searchQuery, grouped: false, expanded: [],
                                           collapsedMatches: [], now: now, calendar: calendar)
        #expect(cache.groupsComputations == 2)
        #expect(cache.snapshotComputations == 3)
        #expect(afterMutation.visibleSessionCount == 2)
    }

    // MARK: - NotchRootView presentation & collapsed display

    @Test func notchPresentationPriorityAndCollapsedDisplayMatchSpec() {
        let now = Date(timeIntervalSince1970: 50_000)
        let running = makeSession("run", .running, provider: .codex, updatedAt: now)
        let thinking = makeSession("think", .thinking, provider: .claudeCode, updatedAt: now.addingTimeInterval(10))
        let waiting = makeSession("wait", .waitingForUser, provider: .claudeCode, updatedAt: now.addingTimeInterval(20))
        let unknown = makeSession("unk", .unknown, provider: .grok, updatedAt: now)
        let finished = makeSession("done", .completed, provider: .codex, updatedAt: now)

        // Presentation precedence: detail > focusedPrompt > finished > list > passive attention > collapsed.
        #expect(NotchRootView.resolvePresentation(
            selectedSession: running, focusedPrompt: waiting, finishedSession: finished,
            attentionSessions: [waiting], isHovering: true
        ) == .detail("run"))
        #expect(NotchRootView.resolvePresentation(
            selectedSession: nil, focusedPrompt: waiting, finishedSession: finished,
            attentionSessions: [waiting], isHovering: true
        ) == .prompt("wait"))
        #expect(NotchRootView.resolvePresentation(
            selectedSession: nil, focusedPrompt: nil, finishedSession: finished,
            attentionSessions: [], isHovering: true
        ) == .finished("done"))
        #expect(NotchRootView.resolvePresentation(
            selectedSession: nil, focusedPrompt: nil, finishedSession: nil,
            attentionSessions: [waiting], isHovering: true
        ) == .list)
        #expect(NotchRootView.resolvePresentation(
            selectedSession: nil, focusedPrompt: nil, finishedSession: nil,
            attentionSessions: [waiting], isHovering: false
        ) == .prompt("wait"))
        #expect(NotchRootView.resolvePresentation(
            selectedSession: nil, focusedPrompt: nil, finishedSession: nil,
            attentionSessions: [], isHovering: false
        ) == .collapsed)

        // focusedPrompt honors pagedID when present and falls back to first otherwise.
        #expect(NotchRootView.focusedPrompt(from: [waiting, running], pagedID: "run")?.id == "run")
        #expect(NotchRootView.focusedPrompt(from: [waiting, running], pagedID: "missing")?.id == "wait")
        #expect(NotchRootView.focusedPrompt(from: [waiting, running], pagedID: nil)?.id == "wait")

        // collapsedDisplay rules: empty -> nil, waiting outranks running, all-unknown -> unknown, newest-first dedup.
        #expect(NotchRootView.collapsedDisplay(activeSessions: [], activeGroupCount: 0) == nil)
        #expect(NotchRootView.collapsedDisplay(activeSessions: [unknown], activeGroupCount: 1)
            == CollapsedNotchDisplay(state: .unknown, providers: [.grok], count: 1))
        #expect(NotchRootView.collapsedDisplay(activeSessions: [running, thinking, unknown], activeGroupCount: 2)
            == CollapsedNotchDisplay(state: .running, providers: [.claudeCode, .codex, .grok], count: 2))
        #expect(NotchRootView.collapsedDisplay(activeSessions: [running, waiting], activeGroupCount: 2)
            == CollapsedNotchDisplay(state: .waitingForUser, providers: [.claudeCode, .codex], count: 2))
    }
}
