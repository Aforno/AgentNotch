import SwiftUI

/// Stable reference box for the detail view's reveal callback so `ActivityDetailPane`
/// can conform to `Equatable` and skip re-rendering on every search keystroke.
@MainActor
private final class DetailRevealBridge {
    var reveal: (String) -> Void = { _ in }
}

private struct ActivityDetailPane: View, Equatable {
    let runtime: AppRuntime
    let session: AgentSession
    let bridge: DetailRevealBridge

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.runtime === rhs.runtime && lhs.session == rhs.session && lhs.bridge === rhs.bridge
    }

    var body: some View {
        ActivityDetailView(runtime: runtime, session: session) { bridge.reveal($0) }
    }
}

/// Browsable history: filters and a session list on the left, the selected session on the right.
struct ActivityCenterView: View {
    let runtime: AppRuntime
    let searchOnOpen: Bool

    @AppStorage(AppPreferences.Key.activityProviderFilter) private var providerFilter = ""
    @AppStorage(AppPreferences.Key.activityStatusFilter) private var statusFilter = StatusFilter.all
    @AppStorage(AppPreferences.Key.activityProjectFilter) private var projectFilter = ""
    @AppStorage(AppPreferences.Key.activityDateFilter) private var dateFilter = DateFilter.all
    @AppStorage(AppPreferences.Key.activityGrouped) private var grouped = true
    @State private var search = ""
    @State private var selection: String?
    @State private var expanded = Set<String>()
    @State private var collapsedMatches = Set<String>()
    @State private var confirmsClear = false
    @State private var cache = ActivityCenterCache()
    @State private var detailBridge = DetailRevealBridge()
    @FocusState private var searchFocused: Bool
    /// Arrow keys, Return, and Delete act on the list only while it holds focus.
    @FocusState private var listFocused: Bool

    private var store: SessionStore { runtime.store }

    private var query: ActivityQuery {
        ActivityQuery(search: search, provider: AgentProvider(rawValue: providerFilter), status: statusFilter,
                      project: projectFilter.nonEmpty, date: dateFilter)
    }

    var body: some View {
        let currentQuery = query
        let snapshot = cache.snapshot(
            for: store.userGroups,
            version: store.version,
            query: currentQuery,
            grouped: grouped,
            expanded: expanded,
            collapsedMatches: collapsedMatches
        )
        let list = snapshot.rows
        detailBridge.reveal = reveal

        return VStack(spacing: 0) {
            header(snapshot)
            Hairline()
            HStack(spacing: 0) {
                sidebar(snapshot, query: currentQuery).frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
                Rectangle().fill(Palette.hairline).frame(width: 0.6)
                Group {
                    if let session = selection.flatMap({ snapshot.sessionByID[$0] }) {
                        ActivityDetailPane(runtime: runtime, session: session, bridge: detailBridge)
                            .equatable()
                            .id(session.id)
                    } else {
                        Text("Select a session").font(Fonts.title).foregroundStyle(Palette.secondaryText)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 760, minHeight: 500)
        .windowSurface()
        .confirmationDialog("Clear finished session history?", isPresented: $confirmsClear) {
            Button("Clear History", role: .destructive) { store.update { $0.removeAll { !$0.isActive } } }
        } message: {
            Text("Active and waiting sessions are kept.")
        }
        .onAppear {
            searchFocused = searchOnOpen
            revealRequested()
        }
        .onChange(of: snapshot.projectKeys, initial: true) { _, keys in
            if !projectFilter.isEmpty, !keys.contains(projectFilter) { projectFilter = "" }
        }
        .onChange(of: currentQuery) {
            let hadCollapsed = !collapsedMatches.isEmpty
            if hadCollapsed { collapsedMatches.removeAll() }
            let updated = hadCollapsed
                ? cache.snapshot(
                    for: store.userGroups, version: store.version, query: currentQuery,
                    grouped: grouped, expanded: expanded, collapsedMatches: []
                )
                : snapshot
            selection = updated.rows.preferredSelection(keeping: selection)
        }
        .onChange(of: snapshot.sessionIDs, initial: true) { _, ids in
            if !ids.contains(where: { $0 == selection }) { selection = list.preferredSelection(keeping: selection) }
        }
        .onChange(of: runtime.requestedSession) { revealRequested() }
        .onChange(of: runtime.searchRequest) { searchFocused = true }
    }

    private func header(_ snapshot: ActivitySnapshot) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Activity").font(Fonts.display)
                Text("\(snapshot.visibleSessionCount) sessions on this Mac").font(Fonts.footnote).foregroundStyle(Palette.secondaryText)
            }
            Spacer()
            metric(.active, count: snapshot.activeCount, color: Palette.active)
            metric(.attention, count: snapshot.attentionCount, color: Palette.attention)
            Menu {
                Toggle("Group by project", isOn: $grouped)
                Button("Clear Finished History…", role: .destructive) { confirmsClear = true }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    /// A count that doubles as a status filter toggle.
    private func metric(_ filter: StatusFilter, count: Int, color: Color) -> some View {
        let selected = statusFilter == filter
        return Button { statusFilter = selected ? .all : filter } label: {
            HStack(spacing: 7) {
                Circle().fill(count > 0 ? color : Palette.quaternaryText).frame(width: 6, height: 6)
                Text(filter.title).font(Fonts.caption)
                Text("\(count)").font(Fonts.counter).monospacedDigit()
            }
            .padding(.horizontal, 9)
            .frame(height: 24)
            .background(selected ? color.opacity(0.2) : Palette.raised, in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func sidebar(_ snapshot: ActivitySnapshot, query currentQuery: ActivityQuery) -> some View {
        let list = snapshot.rows
        return VStack(spacing: 0) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass").foregroundStyle(Palette.tertiaryText)
                TextField("Search sessions", text: $search).textFieldStyle(.plain).focused($searchFocused)
                filterMenu(projects: snapshot.projects, isFiltered: currentQuery.isFiltered)
            }
            .font(Fonts.bodyEmphasis)
            .padding(.horizontal, 9)
            .frame(height: 32)
            .background(Palette.raised, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .padding(12)
            Hairline()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if grouped {
                            ForEach(list.sections) { section in
                                Label(section.title, systemImage: "folder")
                                    .font(Fonts.footnote)
                                    .foregroundStyle(Palette.tertiaryText)
                                    .padding(EdgeInsets(top: 8, leading: 10, bottom: 4, trailing: 10))
                                ForEach(section.groups) { group in
                                    let open = list.expanded.contains(group.id)
                                    row(group.root, isFiltered: currentQuery.isFiltered, isExpanded: group.members.count > 1 ? open : nil)
                                    if open { ForEach(group.members.dropFirst()) { row($0, isFiltered: currentQuery.isFiltered) } }
                                }
                            }
                        } else {
                            ForEach(list.sessions) { row($0, isFiltered: currentQuery.isFiltered) }
                        }
                    }
                    .padding(8)
                }
                .onChange(of: selection, initial: true) { _, id in
                    if let id { proxy.scrollTo(id, anchor: .center) }
                }
            }
            .focusable()
            .focused($listFocused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                guard listFocused, !snapshot.sessionIDs.isEmpty, direction == .up || direction == .down else { return }
                let ids = snapshot.sessionIDs
                let index = selection.flatMap(ids.firstIndex) ?? -1
                selection = ids[min(max(index + (direction == .down ? 1 : -1), 0), ids.count - 1)]
            }
            .onDeleteCommand {
                guard listFocused, let session = selection.flatMap({ snapshot.sessionByID[$0] }), !session.isActive else { return }
                store.update { $0.removeAll { $0.id == session.id } }
            }
            .onKeyPress(.return) {
                guard listFocused, let session = selection.flatMap({ snapshot.sessionByID[$0] }),
                      let destination = OpenDestination.all(for: session).first else { return .ignored }
                destination.open()
                return .handled
            }
            .overlay {
                if list.sessions.isEmpty { Text("No matching sessions").font(Fonts.caption).foregroundStyle(Palette.secondaryText) }
            }
        }
    }

    private func filterMenu(projects: [ActivityProjectOption], isFiltered: Bool) -> some View {
        Menu {
            Picker("Provider", selection: $providerFilter) {
                Text("All providers").tag("")
                ForEach(AgentProvider.allCases) { Text($0.displayName).tag($0.rawValue) }
            }
            Picker("Status", selection: $statusFilter) {
                ForEach(StatusFilter.allCases) { Text($0.title).tag($0) }
            }
            Picker("Project", selection: $projectFilter) {
                Text("All projects").tag("")
                ForEach(projects) { Text($0.title).tag($0.key) }
            }
            Picker("Date", selection: $dateFilter) {
                ForEach(DateFilter.allCases) { Text($0.title).tag($0) }
            }
            if isFiltered {
                Divider()
                Button("Clear Filters") { clearFilters() }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(isFiltered ? Palette.active : Palette.tertiaryText)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Filter sessions")
    }

    private func row(_ session: AgentSession, isFiltered: Bool, isExpanded: Bool? = nil) -> some View {
        HStack(spacing: 2) {
            if let isExpanded {
                Button {
                    if isFiltered { collapsedMatches.formSymmetricDifference([session.id]) }
                    else { expanded.formSymmetricDifference([session.id]) }
                } label: {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right").font(Fonts.glyph)
                }
                .buttonStyle(NotchButtonStyle(kind: .glyph(size: 20)))
                .accessibilityLabel(isExpanded ? "Collapse agent group" : "Expand agent group")
            } else if grouped {
                Spacer().frame(width: session.isSubagent ? 42 : 20)
            }
            Button {
                selection = session.id
                listFocused = true
            } label: { ActivityRow(session: session, selected: selection == session.id) }
                .buttonStyle(.plain)
                .contextMenu {
                    ForEach(OpenDestination.all(for: session)) { destination in
                        Button(destination.title) { destination.open() }
                    }
                    Button("Copy Summary") {
                        let summary = ActivityDetailView.markdownSummary(for: session)
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(summary, forType: .string)
                    }
                    if !session.isActive {
                        Button("Remove from History", role: .destructive) {
                            store.update { $0.removeAll { $0.id == session.id } }
                        }
                    }
                }
        }
        .id(session.id)
    }

    private func clearFilters() {
        providerFilter = ""
        statusFilter = .all
        projectFilter = ""
        dateFilter = .all
        search = ""
    }

    /// Clears filters so the session is listed, expands its group, and selects it.
    private func reveal(_ id: String) {
        clearFilters()
        if let group = store.group(containing: id) { expanded.insert(group.id) }
        selection = id
    }

    private func revealRequested() {
        guard case let .activityCenter(id) = runtime.requestedSession, store.session(id) != nil else { return }
        reveal(id)
        runtime.consumeRequestedSession()
    }
}

private struct ActivityRow: View {
    let session: AgentSession
    let selected: Bool
    @State private var hovering = false

    var body: some View {
        let title = session.displayTitle
        HStack(spacing: 10) {
            ProviderIcon(provider: session.provider, size: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Fonts.bodyEmphasis)
                // The project only when the title did not already fall back to it.
                Text([session.projectName == title ? nil : session.projectName, session.activity]
                    .compactMap(\.self).joined(separator: " · "))
                    .font(Fonts.footnote)
                    .foregroundStyle(Palette.secondaryText)
            }
            .lineLimit(1)
            Spacer(minLength: 6)
            VStack(alignment: .trailing, spacing: 3) {
                StateIndicator(state: session.state, size: 9)
                ElapsedLabel(since: session.updatedAt)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .background(selected ? Palette.raisedStrong : hovering ? Palette.raised : .clear,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .help(title)
    }
}
