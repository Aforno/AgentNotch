import Foundation
import Testing
@testable import AgentsNotch

struct ActivityQueryTests {
    private let group = SessionGroup(members: [
        AgentSession(event: AgentEvent(sessionId: "root", provider: .codex, state: .running, activity: "Running")),
        AgentSession(event: AgentEvent(sessionId: "child", provider: .codex, state: .waitingForUser,
                                       activity: "Needs approval", parentSessionId: "root")),
    ])

    @Test func attentionShowsTheWaitingChildEvenWhenItsParentWasSelected() {
        let query = ActivityQuery(status: .attention)
        let grouped = ActivityRows([group], query: query, grouped: true)
        #expect(grouped.sessions.map(\.id) == ["root", "child"])
        #expect(grouped.preferredSelection(keeping: "root") == "child")
        #expect(grouped.preferredSelection(keeping: nil) == "child")

        let other = AgentSession(event: AgentEvent(sessionId: "other", provider: .codex, state: .waitingForUser, activity: "Waiting"))
        let multiple = ActivityRows([SessionGroup(members: [other]), group], query: query, grouped: true)
        #expect(multiple.preferredSelection(keeping: "root") == "child")

        let flat = ActivityRows([group], query: query, grouped: false)
        #expect(flat.sessions.map(\.id) == ["child"])
    }

    @Test func searchHonorsDisclosureWithoutChangingTheUnfilteredList() {
        let query = ActivityQuery(search: "approval")
        let collapsed = ActivityRows([group], query: query, grouped: true, collapsedMatches: ["root"])
        #expect(collapsed.sessions.map(\.id) == ["root"])
        #expect(collapsed.preferredSelection(keeping: "child") == "root")

        let unfiltered = ActivityRows([group], query: ActivityQuery(), grouped: true, expanded: ["root"])
        #expect(unfiltered.preferredSelection(keeping: "child") == "child")
        #expect(ActivityRows([group], query: ActivityQuery(), grouped: true).sessions.map(\.id) == ["root"])
    }

    @Test func searchIncludesTheDisplayedRepositoryNameOfAWorktree() {
        var root = group.root
        root.cwd = "/tmp/worktrees/123"
        root.projectName = "AgentNotch"
        let results = ActivityRows([SessionGroup(members: [root])], query: ActivityQuery(search: "agentnotch"), grouped: false)
        #expect(results.sessions.map(\.id) == ["root"])
    }

    @Test @MainActor func delayedEventInvalidatesSearchWithoutChangingTheLatestActivity() {
        let store = SessionStore()
        let cache = ActivityCenterCache()
        func ingest(_ activity: String, at time: TimeInterval) {
            store.ingest(AgentEvent(sessionId: "s", provider: .codex, state: .running, activity: activity,
                                    timestamp: Date(timeIntervalSince1970: time)))
        }
        func matches(_ text: String) -> [String] {
            cache.snapshot(for: store.userGroups, version: store.version, query: ActivityQuery(search: text),
                           grouped: false, expanded: [], collapsedMatches: []).sessionIDs
        }

        ingest("Oldest", at: 0)
        for index in 1..<AgentSession.eventLimit { ingest("Running", at: Double(index)) }
        #expect(matches("Oldest") == ["s"])
        ingest("Delayed", at: 1.5)
        #expect(matches("Delayed") == ["s"])
        #expect(matches("Oldest").isEmpty)
    }

    @Test @MainActor func cachedSearchIndexBuildsLazilyUpdatesIncrementallyEvictsAndMatchesUnicodeParity() {
        var s1 = AgentSession(event: AgentEvent(
            sessionId: "s1", provider: .claudeCode, state: .running, activity: "Workflow · Build…",
            timestamp: Date(timeIntervalSince1970: 1_000), task: "Café Straße ﬁle", cwd: "/repo/alpha"
        ))
        s1.projectName = "AlphaProj"
        s1.agentRole = "Reviewer"
        s1.recentFiles = ["/repo/alpha/Sources/Engine.swift"]
        s1.plan = AgentPlan(title: "Release Plan", steps: [AgentStep(id: "p1", title: "Verify DMG", status: .pending)], updatedAt: .now)
        s1.workflows = [AgentWorkflow(id: "w1", title: "CI Flow", status: .running,
                                      steps: [AgentStep(id: "ws1", title: "Upload Artifact", status: .inProgress)], updatedAt: .now)]

        let s2 = AgentSession(event: AgentEvent(
            sessionId: "s2", provider: .codex, state: .completed, activity: "Finished tests",
            timestamp: Date(timeIntervalSince1970: 1_100), task: "Fix socket backlog", cwd: "/repo/beta"
        ))

        let groups = [SessionGroup(members: [s1]), SessionGroup(members: [s2])]
        let cache = ActivityCenterCache()

        // Non-search snapshots must not build the search index.
        _ = cache.snapshot(for: groups, version: 1, query: ActivityQuery(), grouped: false, expanded: [], collapsedMatches: [])
        #expect(cache.searchIndexBuilds == 0)

        // First search builds folded entries once; rotating queries reuses them with zero extra builds.
        let checks: [(query: String, expected: [String])] = [
            ("café", ["s1"]),
            ("Cafe\u{0301}", ["s1"]),
            ("cafe", []),
            ("strasse", ["s1"]),
            ("file", ["s1"]),
            ("engine.swift", ["s1"]),
            ("verify dmg", ["s1"]),
            ("upload artifact", ["s1"]),
            ("workflow · build", ["s1"]),
            ("backlog", ["s2"]),
            ("codex", ["s2"]),
            ("claude", ["s1"]),
            ("nonexistent", []),
        ]
        for check in checks {
            let query = ActivityQuery(search: check.query)
            let cached = cache.snapshot(for: groups, version: 1, query: query, grouped: false, expanded: [], collapsedMatches: [])
            let direct = ActivityRows(groups, query: query, grouped: false)
            #expect(cached.sessionIDs == check.expected, "cached query \(check.query)")
            #expect(direct.sessions.map(\.id) == check.expected, "direct query \(check.query)")
        }
        #expect(cache.searchIndexBuilds == 2)
        #expect(cache.searchIndexCount == 2)

        // Updating only s2 rebuilds only s2 (1 build, not 2).
        var updatedS2 = s2
        updatedS2.apply(AgentEvent(
            sessionId: "s2", provider: .codex, state: .running, activity: "Deploying hotfix",
            timestamp: Date(timeIntervalSince1970: 1_200)
        ))
        let updatedGroups = [SessionGroup(members: [s1]), SessionGroup(members: [updatedS2])]
        let hotfixSnap = cache.snapshot(
            for: updatedGroups, version: 2, query: ActivityQuery(search: "hotfix"),
            grouped: false, expanded: [], collapsedMatches: []
        )
        #expect(hotfixSnap.sessionIDs == ["s2"])
        #expect(cache.searchIndexBuilds == 3)

        // Removing s1 evicts it from the search index.
        let shrunkGroups = [SessionGroup(members: [updatedS2])]
        _ = cache.snapshot(
            for: shrunkGroups, version: 3, query: ActivityQuery(search: "hotfix"),
            grouped: false, expanded: [], collapsedMatches: []
        )
        #expect(cache.searchIndexCount == 1)
    }
}
