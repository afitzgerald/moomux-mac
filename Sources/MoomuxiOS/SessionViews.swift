import MoomuxKit
import SwiftUI

/// Both screens on one path type. Mixing `navigationDestination(for:)` with
/// `navigationDestination(isPresented:)` pushed an *empty* destination when the
/// deep link opened the terminal at launch — a back chevron and nothing else —
/// so there is one route enum and one destination.
/// The size an attached pane opens at. Shared between the list's menu, which
/// sets it, and `TerminalScreen`, which reads it when building a surface.
enum TerminalFontSize {
    static let key = "terminalFontSize"
    static let `default` = 11.0
    /// The range that is useful on a phone: the window reflows to this client,
    /// so 8pt is ~62 columns and 16pt is ~30. Below ~50 a diff hard-wraps
    /// mid-token; above it prose gets hard to read at arm's length.
    static let choices: [Double] = [8, 9, 10, 11, 12, 14, 16]

    /// What a pinch may reach. Wider than the menu, narrower than ghostty's
    /// 4–64: past these a phone pane is either unreadable or a dozen columns.
    static func clamped(_ size: Double) -> Double { min(max(size, 6), 24) }

    /// The menu's sizes plus whatever a pinch saved, or the picker's
    /// selection matches no tag and it renders blank.
    static func choices(including size: Double) -> [Double] {
        choices.contains(size) ? choices : (choices + [size]).sorted()
    }
}

enum Route: Hashable {
    case detail(Session.ID)
    case terminal(Session.ID)
    case changes(Session.ID)
    case fileDiff(Session.ID, String)

    var sessionID: Session.ID {
        switch self {
        case let .detail(id), let .terminal(id), let .changes(id), let .fileDiff(id, _): id
        }
    }
}

// MARK: - List

/// Project-first, the same order the core served — `AppState.projectFirstRows`
/// is the Mac sidebar's source too, so the two front ends cannot disagree
/// about what is in the list or what order it is in.
struct SessionListView: View {
    /// Scales with Dynamic Type, as the `.body` text beside it does.
    @ScaledMetric(relativeTo: .body) private var gridFont = SidebarGrid.phoneFont
    @Bindable var app: AppState
    let computers: ComputerStore
    let select: (UUID) -> Void
    let add: () -> Void
    let forget: (UUID) -> Void
    @State private var showingComputers = false
    @State private var showingSettings = false
    /// The folder a Rename… is open for, and the text being typed. An alert
    /// rather than the Mac's sheet: one field, one question.
    @State private var renaming: String?
    @State private var renameTo = ""
    /// `-newSession YES` opens the sheet at launch — the screenshot seam, same
    /// idea as `-openSession` below.
    @State private var creating = UserDefaults.standard.bool(forKey: "newSession")
    @State private var showingNotes = false
    @State private var showingAcknowledgements = false
    /// Select mode: the list's own edit-mode checkmarks, bound to
    /// `AppState.marked`, for a batch delete.
    @State private var selecting = false
    /// Screenshot seam. There is no way to tap a row from `simctl`, so
    /// `-openSession <id>` opens one straight away and `make ios-shot
    /// SESSION=<id>` can photograph the detail screen. A `UserDefaults` key,
    /// so it costs nothing when unset. `-changes YES` goes on to the diff's
    /// file list, and `-diffFile <path>` to one file in it. `-attach YES
    /// -browser YES` opens the pane's Browser over it.
    @State private var path: [Route] = {
        let defaults = UserDefaults.standard
        guard let id = defaults.string(forKey: "openSession") else { return [] }
        if defaults.bool(forKey: "attach") { return [.detail(id), .terminal(id)] }
        if let file = defaults.string(forKey: "diffFile") {
            return [.detail(id), .changes(id), .fileDiff(id, file)]
        }
        return defaults.bool(forKey: "changes") ? [.detail(id), .changes(id)] : [.detail(id)]
    }()

    /// The default lens: `AppState.projectFirstRows`, the Mac's too — one
    /// flat list with the project headers as rows, so they drag.
    @ViewBuilder
    private var projectFirstRows: some View {
        let rows = app.projectFirstRows
        ForEach(rows) { row in
            switch row {
            case let .project(name, hidden):
                ProjectHeader(app: app, name: name, count: hidden).selectionDisabled()
            case let .row(.folder(name, collapsed, count), project):
                FolderHeader(app: app, name: name, collapsed: collapsed,
                             count: count, project: project, renaming: $renaming)
                    .selectionDisabled()
            case let .row(.session(session, folder), _):
                // A session sits one level in from the header it is grouped
                // under: 1 under a project, 2 under a folder.
                sessionRow(session, indent: folder.isEmpty ? 1 : 2)
            }
        }
        // Dragging a project header reorders the projects; see
        // `folderFirstRows`' `onMove` for the rest.
        .onMove { app.move(rows.map(\.slot), from: $0, to: $1) }
    }

    /// Go to the session a tapped banner named, once the app knows enough to
    /// choose between its pane and its detail: the session must be in the
    /// list and its live state in, or a cold launch lands on detail for a
    /// session that is in fact running. Until then `selectedSessionID` stays
    /// set and the `onChange`s below call this again.
    private func openTappedSession() {
        guard let id = app.selectedSessionID, app.connection == .connected,
              let session = app.session(id: id), app.views[id] != nil else { return }
        // Same gate as the row tap: attaching revives a parked session and
        // relaunches its agent, and a banner can outlive the tmux it was
        // raised for.
        if app.isAlive(session) { showTerminal(id) }
        else if path.last != .detail(id) { path.append(.detail(id)) }
        app.selectedSessionID = nil
    }

    /// Show a session's pane, reusing the one already in the stack rather
    /// than pushing a second.
    ///
    /// Pushing blindly is wasteful in a way that shows: each `TerminalScreen`
    /// is its own `Attach`, so pane → ⓘ → Review would leave two tmux clients
    /// on one session, the buried one still holding a size the visible one
    /// then fights over. Truncating to the existing terminal also puts Back
    /// where it belongs — at the list, not at a stale copy of the same pane.
    ///
    /// A terminal for a *different* session is dropped rather than buried, for
    /// the same reason: a tapped banner (`onChange(of: selectedSessionID)`)
    /// would otherwise push B's pane over A's, and the buried one keeps its
    /// `AttachChannel` open — two tmux clients, with A sized to this phone
    /// until the user pops back through it.
    private func showTerminal(_ id: Session.ID) {
        if let at = path.firstIndex(of: .terminal(id)) {
            path.removeSubrange((at + 1)...)
            return
        }
        if let at = path.firstIndex(where: { if case .terminal = $0 { true } else { false } }) {
            path.removeSubrange(at...)
        }
        path.append(.terminal(id))
    }

    /// Take a session's pane out of the stack before its tmux goes, so a
    /// Kill tmux from detail lands on detail rather than on a pane whose
    /// reconnect would stand the session straight back up.
    private func leaveTerminal(_ id: Session.ID) {
        path.removeAll { $0 == .terminal(id) }
    }

    private func closeAfterDelete(_ id: Session.ID) {
        path.removeAll { $0 == .terminal(id) || $0 == .detail(id) }
    }

    /// One session. Shared by both lenses, and the only place the tap rule
    /// lives.
    ///
    /// Tapping a live row attaches — that is the primary action and it should
    /// not be buried. A *parked* row opens detail instead, because `Attach`
    /// calls `EnsureTmux` and would revive the session: measured, a tap on a
    /// parked row stood a tmux session and its agent back up within a second.
    /// The Mac sidebar gates auto-attach on `isAlive` for exactly this reason,
    /// and a phone needs it more, not less — a tap is the only gesture there
    /// is, so a mis-tap while scrolling would start an agent.
    @ViewBuilder
    private func sessionRow(_ session: Session, indent: Int) -> some View {
        // `onTapGesture`, not a `Button`: a Button's own gesture recogniser
        // wins the long press, which the drag below needs.
        SessionRow(app: app, session: session)
            .contentShape(Rectangle())
            .accessibilityAddTraits(.isButton)
            // Off in Select mode, where a tap is the list's own checkmark.
            .gesture(TapGesture().onEnded {
                if app.isAlive(session) { showTerminal(session.id) }
                else { path.append(.detail(session.id)) }
            }, including: selecting ? .none : .all)
            .tag(session.id)
            // No `.draggable`: the long press belongs to the list's own
            // `onMove` drag. Review used to be a context
            // menu here, and two things on one long press means one loses.
            .swipeActions(edge: .trailing) {
                Button(session.archived ? "Unarchive" : "Archive") {
                    app.setArchived(session, !session.archived)
                }
                .tint(.indigo)
                Button(session.pinned ? "Unpin" : "Pin") {
                    app.setPinned(session, !session.pinned)
                }
                .tint(.orange)
                Button("Details") { path.append(.detail(session.id)) }
                    .tint(.gray)
            }
            // Review is the one action worth taking *without* leaving the
            // list: it opens the diff in the session's own tmux, ready for
            // when you attach. Detail has it too.
            // Changes sits beside it and needs git, not tmux, so it is there
            // for a parked session too.
            .swipeActions(edge: .leading) {
                if app.canDiff(session) {
                    Button("Changes") { path.append(.changes(session.id)) }
                        .tint(.teal)
                }
                if app.canReview(session) {
                    Button("Review") {
                        app.review(session)
                        showTerminal(session.id)
                    }
                    .tint(.blue)
                }
            }
            // `rowIndent`, not `indent`: a session pays for the disclosure
            // column it has no chevron for, which is what puts its state icon
            // one clean step right of the icon of the header above it.
            .padding(.leading, SidebarGrid.rowIndent(indent - 1, gridFont))
            // The folder-first lens has no card per project, so the header
            // band is what groups; rules between sessions would fight it.
            .listRowSeparator(app.folderView ? .hidden : .automatic)
    }


    /// The folder-first lens — `Snapshot.FolderRows`: every folder at the top
    /// level with a project subheader under it, then the sessions filed
    /// nowhere, by project, last. One flat list rather than sections, because
    /// the top level is folders and a section header cannot nest.
    ///
    /// A project *subheader* inside a folder folds locally
    /// (`AppState.setFolderProject`), not through `SetProjectCollapsed`: the
    /// same project has a subheader under every folder it has members in, and
    /// folding all of them plus the loose block at once is not what a
    /// disclosure triangle means.
    @ViewBuilder
    private var folderFirstRows: some View {
        let rows = app.folderSidebarRows
        ForEach(rows) { row in
            switch row {
            case let .folder(name, collapsed, count):
                FolderHeader(app: app, name: name, collapsed: collapsed,
                             count: count, project: "", level: 0,
                             renaming: $renaming)
                    .selectionDisabled()
            case let .project(folder, name, collapsed, hidden):
                // The loose block — the sessions filed nowhere — is a *real*
                // project header, folded by the core's `SetProjectCollapsed`.
                // Only a genuine subheader inside a folder folds locally.
                //
                // Rendering both the same way is a one-way door: `AppState.
                // collapsedGroups` derives the loose block's key from the
                // core's flag, so a local toggle writes a set that is never
                // consulted for it and the block can never be expanded again.
                if folder.isEmpty {
                    ProjectHeader(app: app, name: name, count: hidden).selectionDisabled()
                } else {
                Button {
                    app.setFolderProject(folder: folder, project: name, expanded: collapsed)
                } label: {
                    HStack(spacing: SidebarGrid.gap) {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .frame(width: SidebarGrid.disclosure(gridFont))
                            .rotationEffect(.degrees(collapsed ? 0 : 90))
                        Text([app.listEmoji(for: name), name]
                            .compactMap { $0 }.joined(separator: " "))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 6)
                    }
                    .contentShape(Rectangle())
                    .padding(.leading, SidebarGrid.indent(1, gridFont))
                }
                .buttonStyle(.plain)
                .accessibilityElement(children: .combine)
                .accessibilityLabel(collapsed && hidden > 0 ? "\(name), collapsed, \(hidden) sessions" : name)
                .selectionDisabled()
                }
            case let .session(session, indent):
                sessionRow(session, indent: indent)
            }
        }
        // A long-press drag in either lens. `onMove` is the only drag a
        // `List` here delivers from its own rows: measured in the simulator,
        // a row's `.dropDestination`, a `List`-wide one, `onInsert` and a
        // header's `.onDrop` all saw nothing while a dragged row hovered over
        // them, though the search field took the same drag.
        //
        // No header is `.moveDisabled`, in either lens. On iOS that also
        // refuses a drop at the header's own index, so a session dragged down
        // onto or just under a folder header went nowhere, and in this lens a
        // collapsed folder took no drop at all. A lifted header moves nothing:
        // `Layout.move` is `.none` for it.
        .onMove { app.move(rows.map(\.slot), from: $0, to: $1) }
    }

    private var computerName: String { computers.saved.current?.displayName ?? "" }

    var body: some View {
        NavigationStack(path: $path) {
            // Bound always; outside edit mode an iOS list ignores a
            // multi-selection tap, so the row's own tap still navigates.
            List(selection: $app.marked) {
                if app.connection.isDown { ConnectionRow(app: app, name: computerName).selectionDisabled() }
                // Connected but the status stream is failing (a core too old
                // for it): every row reads unknown, and this says why.
                if !app.connection.isDown, let error = app.statusError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .labelStyle(RowLabel())
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .selectionDisabled()
                }
                if app.folderView { folderFirstRows } else { projectFirstRows }
            }
            .environment(\.editMode, .constant(selecting ? .active : .inactive))
            .listStyle(.insetGrouped)
            .environment(\.defaultMinListHeaderHeight, 0)
            .contentMargins(.top, 0, for: .scrollContent)
            // Inline: on a phone a large title costs a row of sessions.
            .navigationBarTitleDisplayMode(.inline)
            // The destination is unconditional and each screen looks its own
            // session up in its own `body`. Resolving it *here* looked
            // identical and was wrong: this closure is not a view body, so the
            // read of `app.sessions` registers no dependency — a deep link that
            // ran before the first snapshot rendered an empty destination (a
            // back chevron and nothing else) and never re-evaluated when the
            // sessions arrived.
            .navigationDestination(for: Route.self) { route in
                switch route {
                case let .detail(id):
                    SessionDetailView(app: app, sessionID: id, showTerminal: showTerminal,
                                      leaveTerminal: leaveTerminal, closeAfterDelete: closeAfterDelete)
                case let .terminal(id):
                    // `.id`: swapping A's pane for B's in the same stack slot must
                    // build a new view, since the attach is made once per view.
                    TerminalScreen(app: app, sessionID: id, computer: computers.saved.current,
                                   push: { path.append($0) }, closeAfterDelete: closeAfterDelete)
                        .id(id)
                case let .changes(id): ChangesScreen(app: app, sessionID: id)
                case let .fileDiff(id, file):
                    // Past the Changes list too: at the end of the files it has nothing left to offer.
                    FileDiffScreen(app: app, sessionID: id, path: file) { path.removeLast(min(2, path.count)) }
                }
            }
            .searchable(text: $app.searchQuery, prompt: "Search names")
            // A session deleted anywhere, the Mac included, takes its
            // Browser's logins with it. Empty is "not loaded yet", not "all
            // deleted"; a computer down to no sessions keeps them until its next.
            .onChange(of: app.sessions, initial: true) { _, sessions in
                // The store's own computer, not `computers.saved.current`,
                // which a switch moves before this list is replaced.
                guard !sessions.isEmpty, let computer = UUID(uuidString: app.notificationKey) else { return }
                let live = Set(sessions.map(\.id))
                BrowserStores.sweep(computer: computer, live: live)
                // Same guard: a route for a session deleted elsewhere would
                // spin on its ProgressView forever.
                path.removeAll { !live.contains($0.sessionID) }
            }
            .refreshable { await app.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Menu {
                        // Disabled, and *checked* off `folderView` rather than
                        // the stored preference: a remembered `folderFirst`
                        // against a core too old to send the layout would
                        // otherwise draw ticked over a project-first list with
                        // no way to clear it. Same rule as the Mac's toolbar.
                        Toggle("Group by Folder", isOn: Binding(
                            get: { app.folderView },
                            set: { app.folderFirst = $0 }
                        ))
                        .disabled(app.folderRows.isEmpty)
                        Toggle("Projects in Folders", isOn: $app.showFolderProjects)
                            .disabled(!app.folderView)
                        Toggle("Archived Only", isOn: $app.showArchived)
                        Button("Select Sessions", systemImage: "checkmark.circle") { selecting = true }
                            .disabled(app.connection.isDown || app.listedSessions.isEmpty)
                        Divider()
                        Button("Settings", systemImage: "gearshape") { showingSettings = true }
                        // Off in a build with no notes baked in (`make ios`).
                        Button("What's New") { showingNotes = true }
                            .disabled(WhatsNew.releases.isEmpty)
                        Button("Acknowledgements") { showingAcknowledgements = true }
                            .disabled(Acknowledgements.text.isEmpty)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                }
                // Alone on the trailing side, so it never pushes the title.
                if app.usage != nil || app.codexUsage != nil {
                    ToolbarItem(placement: .topBarTrailing) { UsageMenu(app: app, computerName: computerName) }
                }
                if selecting {
                    // Mail's Select mode: Done on top, the actions in thumb reach.
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { selecting = false; app.marked = [] }
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button("Merged or Closed") { app.markFinished() }
                            .disabled(!app.hasFinished)
                    }
                    ToolbarSpacer(.flexible, placement: .bottomBar)
                    ToolbarItem(placement: .bottomBar) {
                        Button("Delete (\(app.batchCandidates.count))", role: .destructive) {
                            app.askDeleteMarked()
                        }
                        .disabled(app.batchCandidates.isEmpty)
                    }
                } else {
                    // Search and create at the bottom, as Mail and Notes do: in
                    // thumb reach, and off the top bar the title needs.
                    DefaultToolbarItem(kind: .search, placement: .bottomBar)
                    ToolbarSpacer(.fixed, placement: .bottomBar)
                    ToolbarItem(placement: .bottomBar) {
                        Button { creating = true } label: { Image(systemName: "plus") }
                            .accessibilityLabel("New Session")
                            .disabled(app.connection.isDown || app.config?.projects.isEmpty != false)
                    }
                }
            }
            // The computer this list is from; its menu switches. A create in
            // flight answers on this computer's store, and a switch would drop
            // a refusal and the form with it, hence `busy` disabling the list.
            .navigationTitle(computerName.isEmpty ? "Moomux" : computerName)
            .toolbarTitleMenu {
                ForEach(computers.saved.list) { computer in
                    Button {
                        if computer.id != computers.saved.currentID { select(computer.id) }
                    } label: {
                        if computer.id == computers.saved.currentID {
                            Label(computer.displayName, systemImage: "checkmark")
                        } else {
                            Text(computer.displayName)
                        }
                    }
                    .disabled(app.busy != nil)
                }
                Divider()
                Button("Manage Computers…", systemImage: "desktopcomputer") { showingComputers = true }
            }
            // Only what is worth reading: a healthy connection says nothing,
            // and a lost one has `ConnectionRow` at the top of the list.
            .navigationSubtitle(app.busy.map { "\($0)…" }
                                ?? (app.connection == .connecting ? "Connecting…" : ""))
            .alert("Rename folder", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("Name", text: $renameTo)
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") {
                    if let from = renaming, !renameTo.trimmed.isEmpty, renameTo.trimmed != from {
                        app.renameFolder(from: from, to: renameTo.trimmed)
                    }
                    renaming = nil
                }
            } message: {
                // Worth saying: the namespace is global, so this is not a
                // per-project rename even though the header sits under one.
                Text("Folders are global — this renames it everywhere.")
            }
            .onChange(of: renaming) { _, folder in renameTo = folder ?? "" }
            // Go to the new session only if the user is still on the list: a create
            // takes tens of seconds, and by then they may be typing in another
            // session's terminal, which a jump would detach.
            .sheet(isPresented: $creating) { NewSessionSheet(app: app, focus: { path.isEmpty }) }
            .sheet(isPresented: $showingSettings) {
                SettingsScreen(app: app, computerName: computerName.isEmpty ? "the connected computer" : computerName)
            }
            .sheet(isPresented: $showingComputers) {
                ComputersSheet(computers: computers, busy: app.busy != nil, select: select, add: add, forget: forget)
            }
            // A refused create reopens its sheet with the form as it was sent,
            // unless another sheet is up; then the alert says where it went.
            .onChange(of: app.failedCreate) { _, failed in
                guard let failed else { return }
                if !creating && !showingSettings && !showingNotes && !showingAcknowledgements
                    && !showingComputers && app.pendingBatchDelete == nil {
                    creating = true
                } else {
                    app.actionError = "Creating session failed: \(failed.error)\n\n"
                        + "Your form is kept: New Session (+) reopens it."
                }
            }
            // "0": every version is newer, so the whole baked history.
            .sheet(isPresented: $showingNotes) { WhatsNewSheet(releases: WhatsNew.releases(after: "0")) }
            .sheet(isPresented: $showingAcknowledgements) { AcknowledgementsSheet() }
            .sheet(isPresented: Binding(
                get: { app.pendingBatchDelete != nil },
                set: { if !$0 { app.dismissBatchDelete() } }
            )) {
                if let ids = app.pendingBatchDelete {
                    BatchDeleteSheet(app: app, ids: ids)
                }
            }
            // A confirmed batch ends Select mode; a cancelled one stays in it.
            .onChange(of: app.deleting) { _, deleting in if !deleting.isEmpty { selecting = false } }
            // A tapped banner is a request to go to that session, and
            // `Notifier` has no way to reach the stack — it sets the
            // selection, which on the Mac *is* the navigation. Cleared after,
            // so tapping a banner for the same session twice works.
            .onChange(of: app.selectedSessionID, initial: true) { _, _ in openTappedSession() }
            // A tap that cold-launched the app lands before the session list
            // does; retry once it is there.
            .onChange(of: app.connection) { _, _ in openTappedSession() }
            .onChange(of: app.views.count) { _, _ in openTappedSession() }
            .onChange(of: app.sessions.count) { _, _ in openTappedSession() }
            .overlay {
                // `.connected`, not merely "not down": `connection` stays
                // `.connecting` until the first call returns, and a remembered
                // host that is asleep or off-tailnet takes the socket's whole
                // 5s deadline to say so — which would read as a confident "no
                // sessions" until it did. Same rule as `refresh` keeping the
                // last-good list: a failed call must not look empty.
                if app.connection == .connected, app.config?.projects.isEmpty == true {
                    // Projects are added on the Mac (Settings → Projects);
                    // without this the phone's + opened a sheet with nothing
                    // to pick and no word on where to go.
                    ContentUnavailableView {
                        Label("No projects yet", systemImage: "folder.badge.plus")
                    } description: {
                        Text("Add a project in Moomux on your Mac — Settings → Projects — "
                             + "and it appears here.")
                    }
                } else if app.sessions.isEmpty, app.connection == .connected {
                    ContentUnavailableView("No sessions", systemImage: "rectangle.on.rectangle")
                }
            }
        }
        // On the stack rather than on the `List`, so it still appears over a
        // pushed pane: every refusal funnels into `actionError`, and the one
        // that needs it most — a review the core refused — is raised from a
        // screen that has just navigated to the terminal as though it worked.
        .alert("Couldn't do that", isPresented: Binding(
            get: { app.actionError != nil },
            set: { if !$0 { app.actionError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(app.actionError ?? "")
        }
    }
}

/// A folder inside a project. Collapsing is one global bit on the core, so it
/// folds that folder in every project at once — `SetFolderCollapsed`'s own
/// behaviour, not something this app decides.
private struct FolderHeader: View {
    /// Scales with Dynamic Type, as the `.body` text beside it does.
    @ScaledMetric(relativeTo: .body) private var gridFont = SidebarGrid.phoneFont
    let app: AppState
    let name: String
    let collapsed: Bool
    let count: Int
    /// Which project's members this header is showing. Empty means every
    /// project, which is what a folder header in the folder-first lens spans
    /// — and what `AppState.setArchived` reads it as. A header drawn *inside*
    /// a project's section must pass that project, or Archive All reaches
    /// sessions it is not showing.
    let project: String
    /// How many levels in: one under a project header, none in the
    /// folder-first lens where a folder *is* the top level.
    var level = 1
    @Binding var renaming: String?

    var body: some View {
        // Row content plus `onTapGesture`, **not** a `Button`. A Button's own
        // gesture swallows the long press, so `.contextMenu` on it never
        // fires — measured: a slow hold on a folder produced nothing at all.
        // Same family as `CLAUDE.md`'s "a tap gesture on a List row's content
        // beats the List's own selection", and the Mac's `FolderHeader` is
        // built this way for the same reason.
        Group {
            HStack(spacing: SidebarGrid.gap) {
                // One chevron, *rotated* rather than swapped for a different
                // glyph — the Mac's `FolderHeader` does the same, and it is
                // why the Mac never had the name-shifts-sideways problem:
                // `chevron.right` and `chevron.down` are not the same width.
                // The fixed frames are this list's version of `SidebarGrid`'s
                // columns, since `folder.fill` is wider than `folder` too.
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .frame(width: SidebarGrid.disclosure(gridFont))
                    .rotationEffect(.degrees(collapsed ? 0 : 90))
                Image(systemName: collapsed ? "folder.fill" : "folder")
                    .foregroundStyle(.secondary)
                    .frame(width: SidebarGrid.icon(gridFont))
                Text(name).font(.subheadline.weight(.medium))
                Spacer(minLength: 6)
            }
            .contentShape(Rectangle())
            .padding(.vertical, 2)
            .padding(.leading, SidebarGrid.indent(level, gridFont))
        }
        .contentShape(Rectangle())
        .onTapGesture { app.setFolder(name: name, collapsed: !collapsed) }
        // The Mac's folder context menu, minus Rename's sheet — a phone gets
        // an alert with a field, which is the same question with less
        // machinery. Delete asks once, as on the Mac, naming the members.
        .contextMenu {
            Button("Rename…") { renaming = name }
            Button("Archive All") { app.setArchived(project: project, folder: name, true) }
            Button("Unarchive All") { app.setArchived(project: project, folder: name, false) }
            Divider()
            Button("Delete…", role: .destructive) { app.pendingFolderDelete = name }
        }
        .alert("Delete folder “\(name)”?", isPresented: Binding(
            get: { app.pendingFolderDelete == name },
            set: { if !$0 { app.pendingFolderDelete = nil } }
        )) {
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) { app.deleteFolder(name: name) }
        } message: {
            Text(app.folderDeleteWarning(for: name))
        }
        // Spoken, not drawn. `CLAUDE.md`: "the *number* is spoken, not drawn:
        // no header renders a count badge any more" — `count` exists to decide
        // what is drawn at all and to fill this label.
        .accessibilityElement(children: .combine)
        .accessibilityLabel(collapsed && count > 0 ? "\(name), collapsed, \(count) sessions" : name)
        // Not `.moveDisabled`, and its long press is still the context menu's:
        // see `folderFirstRows`' `onMove`.
    }
}

/// A project header, and the control that expands it.
///
/// Tappable because the list now draws the core's layout, which honours
/// `SetProjectCollapsed` — so a collapsed project renders as a header with
/// nothing under it, and without this there is no way to open it again. The
/// flag is the core's and survives a restart, so it reads the same in both
/// front ends.
private struct ProjectHeader: View {
    /// Scales with Dynamic Type, as the `.body` text beside it does.
    @ScaledMetric(relativeTo: .body) private var gridFont = SidebarGrid.phoneFont
    let app: AppState
    let name: String
    /// What a collapsed header is hiding. Spoken in the accessibility label,
    /// never drawn — same rule as `FolderHeader`.
    let count: Int

    var body: some View {
        let expanded = app.projectExpanded(name)
        HStack(spacing: SidebarGrid.gap) {
            Image(systemName: "chevron.right")
                .font(.caption2)
                .frame(width: SidebarGrid.disclosure(gridFont))
                .rotationEffect(.degrees(expanded ? 90 : 0))
            // An empty emoji draws nothing rather than a computed glyph,
            // same as the Mac app — `emoji(for:)` returns only what the
            // core serves as `project_emoji`, and `listEmoji` nothing at all
            // while the ⋯ menu's Show Project Emoji is off.
            Text([app.listEmoji(for: name), name].compactMap { $0 }.joined(separator: " "))
            Spacer(minLength: 6)
        }
        .font(.footnote.weight(.semibold))
        .textCase(.uppercase)
        .contentShape(Rectangle())
        // `onTapGesture`, not a `Button`: a Button's own gesture recogniser
        // wins the long press, which dragging the project needs.
        .onTapGesture { app.setProject(name, expanded: !expanded) }
        // The band is the divider; a rule above or below it would double it.
        .listRowSeparator(.hidden)
        .listRowBackground(band(expanded: expanded))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(expanded || count == 0 ? name : "\(name), collapsed, \(count) sessions")
        .accessibilityAction { app.setProject(name, expanded: !expanded) }
        // Not `.moveDisabled`: see `folderFirstRows`' `onMove`.
    }

    /// A tab on its group: rounded top, square bottom while the sessions sit
    /// under it. Collapsed there is nothing under it, so it closes all four
    /// corners and steps in so neighbouring projects do not fuse.
    private func band(expanded: Bool) -> some View {
        let r: CGFloat = expanded ? 0 : 12
        return ZStack {
            Color(uiColor: .secondarySystemGroupedBackground)
            UnevenRoundedRectangle(topLeadingRadius: 12, bottomLeadingRadius: r,
                                   bottomTrailingRadius: r, topTrailingRadius: 12)
                .fill(Color(uiColor: .tertiarySystemGroupedBackground))
                .padding(.vertical, expanded ? 0 : 2)
        }
    }
}

private struct SessionRow: View {
    /// Scales with Dynamic Type, as the `.body` text beside it does.
    @ScaledMetric(relativeTo: .body) private var gridFont = SidebarGrid.phoneFont
    let app: AppState
    let session: Session

    var body: some View {
        // One line: state icon, name, badges right-aligned, same as the Mac.
        // A second line for the badges cost about half a row of height per
        // session and pushed three sessions off a phone's screen. A long name
        // truncates instead, which is the cheaper loss: the badges are
        // fixed-width and the tail of a name is usually the least
        // distinguishing part of it.
        //
        // The quip is not here either — it is on the pane's title, where it is
        // about the session you are in rather than one of thirty you are
        // scrolling past.
        HStack(spacing: SidebarGrid.gap) {
            // `AgentState.symbol` and `PRInfo.Badge.symbol` live in the Kit
            // and the colors come from `SessionTheme`, which reads the palette
            // the core serves — so this row and the Mac sidebar agree by
            // construction rather than by two tables kept in step.
            Image(systemName: app.state(for: session).symbol)
                .foregroundStyle(SessionTheme.color(app.state(for: session), app.palette))
                .frame(width: SidebarGrid.icon(gridFont))
                .accessibilityLabel(app.state(for: session).label)
            Text(session.name)
                .font(.body)
                .foregroundStyle(app.state(for: session) == .parked ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 6)
            // The Kit's row, as plain labels: the row's own tap attaches.
            SessionBadges(app: app, session: session, spacing: 5) { label, _, _ in
                label
            }
            .lineLimit(1)
            .layoutPriority(1)
            .font(.caption2)
        }
        .contentShape(Rectangle())
        .padding(.vertical, 2)
    }
}

// MARK: - Detail

struct SessionDetailView: View {
    let app: AppState
    let sessionID: Session.ID
    /// Review opens a window *inside the session's tmux*, so it is only worth
    /// anything if the app then shows that tmux. On the Mac the pane is
    /// already on screen and the window switch just happens; here the screen
    /// has to follow, or the action looks like it did nothing. A closure
    /// rather than the path itself: the list owns how the stack is shaped,
    /// including reusing a pane already on it.
    let showTerminal: (Session.ID) -> Void
    /// Kill tmux's half of the stack: the session's pane leaves it first.
    let leaveTerminal: (Session.ID) -> Void
    /// Close both the detail and any attached pane when deleting the session.
    let closeAfterDelete: (Session.ID) -> Void
    @State private var confirmingKill = false
    @State private var edit: SessionEdit?

    var body: some View {
        if let session = app.session(id: sessionID) {
            detail(session)
        } else {
            // Before the first snapshot, and after a delete.
            ProgressView().controlSize(.small)
        }
    }

    @ViewBuilder
    private func detail(_ session: Session) -> some View {
        List {
            Section {
                // Not gated, unlike the row tap: reviving a parked session
                // is fine as a deliberate button press — it is a mis-tap
                // while scrolling the list that must not start an agent.
                //
                // Through `showTerminal`, not a `NavigationLink`: reached
                // from a pane (row → ⓘ) the stack already holds this
                // session's terminal, and pushing a second one leaves two
                // `Attach`es on one tmux session fighting over its size.
                Button {
                    showTerminal(session.id)
                } label: {
                    Label("Attach", systemImage: "terminal")
                }
            }
            // What the last action on this session had to say — a create's
            // userscript warnings or a first prompt that did not land.
            if let hint = app.sessionHints[session.id] {
                Section("Last action") {
                    Text(hint).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            Section {
                LabeledContent("State") {
                    HStack(spacing: 6) {
                        Image(systemName: app.state(for: session).symbol)
                            .foregroundStyle(SessionTheme.color(app.state(for: session), app.palette))
                        Text(app.label(for: session))
                    }
                }
                if let quip = app.quip(for: session) {
                    LabeledContent("Doing", value: quip)
                }
                LabeledContent("Project", value: session.project)
                LabeledContent("Branch", value: session.branch)
                LabeledContent("Agent", value: session.agentName)
                if session.dangerous {
                    Label("Permissions skipped", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
            }
            // Branch and project are what gets pasted elsewhere; the Mac's
            // detail fields are selectable for the same reason.
            .textSelection(.enabled)

            // Tappable here rather than in the list: the row's own tap
            // attaches, and a 12pt glyph beside it is a mis-tap waiting to
            // start a tmux client you did not want. In detail they are full
            // rows with room to aim at.
            Section {
                // A link, not `showTerminal`: nothing here attaches, and a
                // parked session's diff is as readable as a live one's.
                NavigationLink(value: Route.changes(session.id)) {
                    Label("View Changes", systemImage: "doc.text.magnifyingglass")
                }
                .disabled(!app.canDiff(session))
                Button {
                    app.review(session)
                    showTerminal(sessionID)
                } label: {
                    Label("Review Changes", systemImage: "plus.forwardslash.minus")
                }
                .disabled(!app.canReview(session))
            } footer: {
                // Why it is greyed, rather than leaving the user to guess. The
                // core refuses a parked session by name rather than reviving
                // it, because asking for a diff must not relaunch an agent.
                if !app.canReview(session) {
                    Text("Review needs a live session.")
                }
            }

            if let status = app.statuses[session.id], status.known || !status.changeSummary.isEmpty {
                Section {
                    LabeledContent("Changes", value: status.changeSummary.isEmpty ? "clean" : status.changeSummary)
                }
            }

            if let pr = app.views[session.id]?.pr {
                Section("Pull request") {
                    LabeledContent("State", value: pr.state)
                    LabeledContent("Checks", value: pr.ci)
                    LabeledContent("Mergeable", value: pr.mergeable)
                    if pr.unresolved > 0 {
                        LabeledContent("Unresolved", value: "\(pr.unresolved)")
                    }
                }
                .textSelection(.enabled)
            }

            let prompt = app.prompt(for: session)
            if !prompt.isEmpty {
                // Long-press copies it — the one thing on this screen you are
                // likely to want back verbatim, to reuse in another session.
                Section("First prompt") { Text(prompt).font(.callout).textSelection(.enabled) }
            }

            SessionActions(app: app, session: session, edit: $edit,
                           kill: { confirmingKill = true },
                           delete: { app.askDelete(session) })
        }
        .labelStyle(RowLabel())
        .navigationTitle(session.name)
        .navigationBarTitleDisplayMode(.inline)
        // One alert, and the information *is* the safeguard — the Mac asks
        // once too, because a second "are you sure" is a reflex while the
        // dirty/unpushed lines are not. `askDelete` re-fetches the worktree
        // status behind this, and until it lands the message says it is
        // checking rather than implying a check that never ran.
        .alert("Delete \(session.name)?", isPresented: Binding(
            get: { app.pendingDelete?.id == session.id },
            set: { if !$0 { app.dismissDelete() } }
        )) {
            Button("Cancel", role: .cancel) { app.dismissDelete() }
            Button("Delete", role: .destructive) {
                app.delete(session)
                closeAfterDelete(session.id)
            }
        } message: {
            Text(app.deleteWarning(for: session))
        }
        .sessionEditing(app: app, session: session, edit: $edit)
        // Confirmed here, unlike the Mac: a phone row is a bigger target for a
        // mis-tap, and this stops an agent mid-thought.
        .confirmationDialog("Stop \(session.name)'s agent?", isPresented: $confirmingKill,
                            titleVisibility: .visible) {
            Button("Kill tmux", role: .destructive) {
                leaveTerminal(session.id)
                app.killTmux(session)
            }
        } message: {
            Text("Its tmux session ends. The worktree and branch stay, and Attach starts it again.")
        }
        .task { await app.loadStatus(for: session.id) }
    }
}

/// Session management rows shared by Details and the terminal's actions sheet.
struct SessionActions: View {
    let app: AppState
    let session: Session
    @Binding var edit: SessionEdit?
    let kill: () -> Void
    let delete: () -> Void

    var body: some View {
        Section { links }
        Section {
            // The Mac row's Folder submenu: none, every folder, or a new one.
            // Not on the list row, because the row's long press is its drag.
            Menu {
                Button("None") { app.setFolder(session, to: "") }
                    .disabled(session.folder.isEmpty)
                let folders = app.folderNames
                if !folders.isEmpty { Divider() }
                ForEach(folders, id: \.self) { name in
                    Button(name) { app.setFolder(session, to: name) }
                        .disabled(name == session.folder)
                }
                Divider()
                Button("New Folder…") { edit = SessionEdit(kind: .newFolder) }
            } label: {
                LabeledContent {
                    Text(session.folder.isEmpty ? "None" : session.folder)
                } label: {
                    Label("Folder", systemImage: "folder")
                }
            }
            Button {
                app.setPinned(session, !session.pinned)
            } label: {
                Label(session.pinned ? "Unpin" : "Pin to Top", systemImage: session.pinned ? "pin.slash" : "pin")
            }
            Button {
                app.setProtected(session, !session.protected)
            } label: {
                Label(session.protected ? "Unprotect" : "Protect from Deletion",
                      systemImage: session.protected ? "lock.open" : "lock")
            }
            Button {
                app.setArchived(session, !session.archived)
            } label: {
                Label(session.archived ? "Unarchive" : "Archive", systemImage: "archivebox")
            }
            edits
        }
        Section {
            // Stopping a runaway agent is a check-in job. The worktree,
            // branch and record stay, and Attach starts it again.
            Button(role: .destructive, action: kill) {
                Label("Kill tmux", systemImage: "stop.circle")
            }
            .disabled(!app.isAlive(session))
            Button(role: .destructive, action: delete) {
                Label("Delete Session", systemImage: "trash")
            }
            .disabled(session.protected)
        }
    }

    @ViewBuilder
    private var edits: some View {
        Button {
            edit = SessionEdit(kind: .rename, text: session.name)
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        Button {
            edit = SessionEdit(kind: .tags, text: session.ticket ?? "", pr: session.pr ?? "")
        } label: {
            Label("Tags…", systemImage: "ticket")
        }
    }

    @ViewBuilder
    private var links: some View {
        if let url = WebLink.url(session.ticket) {
            Link(destination: url) { Label("Ticket", systemImage: "ticket") }
        }
        if let url = WebLink.url(session.pr) {
            Link(destination: url) {
                Label("Pull request", systemImage: "arrow.triangle.pull")
            }
        }
        // Hidden without MergeRight installed, where the scheme
        // opens nothing (`canOpenURL` needs the scheme listed in
        // LSApplicationQueriesSchemes).
        if let link = app.mergeRightLink(for: session),
           UIApplication.shared.canOpenURL(link) {
            Link(destination: link) {
                Label("Open in MergeRight", systemImage: "arrow.up.forward.app")
            }
        }
    }
}

/// A Rename…, Tags… or New Folder… in progress: which question, and the
/// fields as typed so far. One optional, so only one alert can be up.
struct SessionEdit: Equatable {
    enum Kind { case rename, tags, newFolder }
    var kind: Kind
    var text = ""
    var pr = ""
    /// Dismissal clears this rather than the whole edit, so an alert button
    /// reads what was typed whichever order SwiftUI runs the two in.
    var shown = true
}

extension View {
    /// The Rename, Tags and New Folder alerts behind `SessionActions`.
    func sessionEditing(app: AppState, session: Session?,
                        edit: Binding<SessionEdit?>) -> some View {
        func showing(_ kind: SessionEdit.Kind) -> Binding<Bool> {
            Binding(get: { edit.wrappedValue.map { $0.kind == kind && $0.shown } ?? false },
                    set: { if !$0 { edit.wrappedValue?.shown = false } })
        }
        let text = Binding(get: { edit.wrappedValue?.text ?? "" },
                           set: { edit.wrappedValue?.text = $0 })
        let pr = Binding(get: { edit.wrappedValue?.pr ?? "" },
                         set: { edit.wrappedValue?.pr = $0 })
        let name = session?.name ?? "the session"
        return self
            .alert("Rename session", isPresented: showing(.rename)) {
                TextField("Name", text: text)
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Rename") {
                    let name = text.wrappedValue.trimmed
                    guard let session, !name.isEmpty, name != session.name else { return }
                    // The whole edit in one call, as the Mac does it: the rename
                    // no-ops when unchanged, and the agent is passed back verbatim
                    // rather than defaulted, since nothing here is changing it.
                    app.edit(session, name: name,
                             agent: session.agentName, dangerous: session.dangerous)
                }
            }
            .alert("New folder", isPresented: showing(.newFolder)) {
                TextField("Name", text: text)
                    .textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Create") {
                    // Filing into a name that does not exist yet is the create —
                    // `SetSessionFolder` makes the folder on first use, as on the Mac.
                    let name = text.wrappedValue.trimmed
                    if let session, !name.isEmpty { app.setFolder(session, to: name) }
                }
            } message: {
                Text("Files \(name) in it. Folders are shared across projects.")
            }
            .alert("Tags", isPresented: showing(.tags)) {
                TextField("Ticket URL", text: text).textInputAutocapitalization(.never)
                TextField("PR URL", text: pr).textInputAutocapitalization(.never)
                Button("Cancel", role: .cancel) {}
                Button("Save") {
                    if let session {
                        app.setTags(session, ticket: text.wrappedValue.trimmed,
                                    pr: pr.wrappedValue.trimmed)
                    }
                }
            }
    }
}

// MARK: - Bits

/// Agent quota and banked resets. Tap for usage details.
private struct UsageMenu: View {
    @Bindable var app: AppState
    let computerName: String
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showingDetails = false

    private var settingsComputerName: String {
        computerName.isEmpty ? "the connected computer" : computerName
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            Button {
                showingDetails = true
            } label: {
                if horizontalSizeClass == .compact {
                    summaries(now: context.date, showResets: false)
                } else {
                    ViewThatFits(in: .horizontal) {
                        summaries(now: context.date, showResets: true)
                        summaries(now: context.date, showResets: false)
                    }
                }
            }
            .accessibilityLabel("Usage")
            .accessibilityValue(accessibilityValue(now: context.date))
        }
        .sheet(isPresented: $showingDetails) {
            NavigationStack {
                TimelineView(.everyMinute) { context in
                    Form {
                        if let usage = app.usage {
                            UsageSection(usage: usage, agent: "Claude", now: context.date, free: app.showFreeQuota)
                        }
                        if let usage = app.codexUsage {
                            UsageSection(usage: usage, agent: "Codex", now: context.date, free: app.showFreeQuota)
                        }
                        Toggle("Show free quota", isOn: $app.showFreeQuota)
                        NavigationLink("Usage Settings") {
                            UsageSettingsScreen(app: app, computerName: settingsComputerName)
                        }
                        NavigationLink("Manage Agents & Models") {
                            AgentsAndModelsScreen(app: app, computerName: settingsComputerName)
                        }
                    }
                }
                .navigationTitle("Usage")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingDetails = false }
                    }
                }
            }
        }
    }

    private func summaries(now: Date, showResets: Bool) -> some View {
        HStack(spacing: 8) {
            if let usage = app.usage { usageSummary(usage, agent: "Claude", now: now, showResets: showResets) }
            if let usage = app.codexUsage { usageSummary(usage, agent: "Codex", now: now, showResets: showResets) }
        }
    }

    private func usageSummary(_ usage: Usage, agent: String, now: Date, showResets: Bool) -> some View {
        let window = summaryWindow(usage, now: now)
        let resets = usage.resetSummary
        return HStack(spacing: 3) {
            AgentMark(agent, size: 12)
            if usage.status == .signedOut {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.caption)
            } else if let window {
                let style = SessionTheme.usage(usage.level(of: window, now: now), app.palette)
                let prefix = window.kind == "session" ? "5h " : ""
                Text("\(prefix)\(usage.percent(of: window, free: app.showFreeQuota))%")
                    .font(.caption)
                    .monospacedDigit()
                    .fontWeight(style.bold ? .bold : .regular)
                    .foregroundStyle(usage.isCurrent ? style.color : .secondary)
                    .fixedSize()
                if !usage.isCurrent && usage.status != .idle {
                    Image(systemName: "clock.badge.exclamationmark").font(.caption2)
                } else if usage.inline(now: now).contains(where: { !$0.headline }) {
                    Image(systemName: "exclamationmark.circle.fill").font(.caption2).foregroundStyle(.orange)
                }
            } else if resets == nil {
                Image(systemName: usage.tokens == nil ? "exclamationmark.circle" : "number.circle")
                    .font(.caption)
            }
            if let resets, showResets || window == nil {
                Text(resets)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .fixedSize()
            }
        }
    }

    private func summaryWindow(_ usage: Usage, now: Date) -> Usage.Window? {
        let session = usage.headline.first { $0.kind == "session" }
        if let session, usage.level(of: session, now: now) != .ok { return session }
        return usage.headline.first { $0.kind == "weekly_all" } ?? session ?? usage.headline.first
    }

    private func accessibilityValue(now: Date) -> String {
        [("Claude", app.usage), ("Codex", app.codexUsage)].compactMap { agent, usage in
            guard let usage else { return nil }
            let details = usage.detail(now: now, agent: agent, free: app.showFreeQuota, includeTokens: false)
            return ([agent] + details).joined(separator: ", ")
        }.joined(separator: "; ")
    }
}

private struct UsageSection: View {
    let usage: Usage
    let agent: String
    let now: Date
    let free: Bool
    @State private var showingTokens = false

    var body: some View {
        Section {
            let weekly = usage.windows.firstIndex { $0.kind == "weekly_all" }
            ForEach(Array(usage.windows.enumerated()), id: \.offset) { index, window in
                if index == weekly {
                    quota(window, scoped: usage.windows.filter { $0.kind == "weekly_scoped" })
                } else if weekly == nil || window.kind != "weekly_scoped" {
                    quota(window)
                }
            }
            ForEach(Array(usage.resetDetail.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let problem = usage.problem(for: agent) {
                Text(problem)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if showingTokens, let tokens = usage.tokens {
                Text("Local tokens (\(tokens.windowDays) days)")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                tokenCount("Input", tokens.input)
                tokenCount("Output", tokens.output)
                tokenCount("Cache read", tokens.cacheRead)
                tokenCount("Cache write", tokens.cacheWrite)
            }
        } header: {
            if usage.tokens != nil {
                Button {
                    withAnimation { showingTokens.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        agentLabel
                        Spacer()
                        Image(systemName: showingTokens ? "chevron.down" : "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(agent)
                .accessibilityValue(showingTokens ? "Tokens expanded" : "Tokens collapsed")
                .accessibilityHint("Shows or hides local token totals")
            } else {
                agentLabel
            }
        }
    }

    private func quota(_ window: Usage.Window, scoped: [Usage.Window] = []) -> some View {
        let reset = window.resets(now: now)
        return VStack(alignment: .leading, spacing: 5) {
            quotaReading(window)
            ForEach(Array(scoped.enumerated()), id: \.offset) { _, model in
                VStack(alignment: .leading, spacing: 3) {
                    quotaReading(model, secondary: true)
                    if let modelReset = model.resets(now: now), modelReset != reset {
                        resetText(modelReset)
                    }
                }
                .padding(.leading, 12)
            }
            if let reset {
                resetText(reset)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .textSelection(.enabled)
    }

    private func quotaReading(_ window: Usage.Window, secondary: Bool = false) -> some View {
        let percent = usage.percent(of: window, free: free)
        let name = switch window.kind {
        case "session": "5-hour"
        case "weekly_all": "Weekly"
        default: window.name
        }
        return LabeledContent {
            (free ? Text("\(percent)% free") : Text("\(percent)% used"))
                .foregroundStyle(secondary ? .secondary : .primary)
                .monospacedDigit()
        } label: {
            Text(name)
                .foregroundStyle(secondary ? .secondary : .primary)
        }
    }

    private func resetText(_ reset: String) -> some View {
        Text(reset.prefix(1).uppercased() + reset.dropFirst())
            .font(.footnote)
            .foregroundStyle(.secondary)
    }

    private var agentLabel: some View {
        HStack(spacing: 6) {
            AgentMark(agent)
            Text(agent)
        }
        .foregroundStyle(.primary)
    }

    private func tokenCount(_ label: String, _ count: Int64) -> some View {
        LabeledContent(label) {
            Text(count, format: .number)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }
}


/// Icon-and-text rows in a `List` or `Form`. A list gives a `Label` a wide
/// icon column and centres each glyph in it, so the text lines up but the gap
/// does not: the pencil sits far from "Rename…", the ticket close to "Tags…",
/// and Photos further from its text than Files. Glyphs pinned
/// to the trailing edge of a column as wide as the widest one make every gap
/// the same 8pt; the price is a slightly ragged left edge of icons.
struct RowLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        Row(configuration: configuration)
    }

    /// A view of its own so the column can grow with Dynamic Type — a fixed
    /// 30pt is overrun by a large glyph at accessibility sizes.
    private struct Row: View {
        let configuration: Configuration
        @ScaledMetric private var width = 30.0

        var body: some View {
            HStack(spacing: 8) {
                configuration.icon.imageScale(.large).frame(width: width, alignment: .trailing)
                configuration.title
            }
        }
    }
}

/// A failed call must not read as "no sessions" — `AppState.refresh` keeps the
/// last good list and reports through `connection`, so this row is the only
/// thing that changes when the core goes away.
///
/// It names the likelier cause when the error says which kind it is: a core
/// that hung up unread is the tailnet listener turning away another account,
/// and one that never answered is off, asleep, or off the tailnet. The Mac's
/// `connection` text is untouched; only this row reads it differently.
private struct ConnectionRow: View {
    let app: AppState
    /// `Computers.Computer.displayName`: a rename, else the pairing link's name, else the host.
    let name: String

    var body: some View {
        if case let .down(why) = app.connection {
            Label(message(why), systemImage: "bolt.horizontal.circle")
                .labelStyle(RowLabel())
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func message(_ why: String) -> String {
        switch ConnectFailure(why) {
        case .refused:
            "\(name) refused this iPhone. Sign in to Tailscale here with the same account as \(name)."
        case .unreachable:
            "Can't reach \(name). Check that Tailscale is on, on this iPhone and on \(name), and that it's awake."
        case nil:
            why
        }
    }
}
