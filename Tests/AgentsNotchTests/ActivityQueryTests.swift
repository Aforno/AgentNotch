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
}
