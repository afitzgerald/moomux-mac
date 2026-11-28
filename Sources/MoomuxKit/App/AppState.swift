#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif
import DiffKit
import Foundation
import GhosttyTerminal
import Observation
import UniformTypeIdentifiers

/// One session's changes against its merge base, in `FileTree` order —
/// directories first, the same order MergeRight lists a PR's files in.
public struct SessionDiff: Sendable {
    /// `uncommitted` first, then `committed`, so the page and its stepper run
    /// in the order the list shows them.
    public var files: [FileChange] { uncommitted + committed }
    /// Files that differ from HEAD: staged, unstaged or untracked.
    public var uncommitted: [FileChange]
    /// Files whose only change is the branch's commits. A pushed PR with
    /// nothing local is all of them — never "local changes".
    public var committed: [FileChange]
    /// The ref the core diffed against; "HEAD" means uncommitted work only.
    public var base: String
    /// The commit the patch was taken against, for `revisions(of:in:)`.
    public var commit: String
    /// The core cut the patch at a file boundary to stay under its cap.
    public var truncated: Bool

    /// `uncommittedPaths` is the core's list, both names of a move included.
    /// It is matched against the parsed files, never counted: it can name a
    /// path the patch has no section for (cut by the cap, or a committed edit
    /// reverted to the base). Against "HEAD" every file is local whatever it
    /// says, which also covers a core too old to send the list.
    public init(patch: String, base: String, commit: String, truncated: Bool, uncommittedPaths: [String]) {
        let files = FileTree.fileOrder(for: DiffParser.files(fromGitDiff: patch))
        let local = Set(uncommittedPaths)
        let allLocal = base == "HEAD" || base.isEmpty
        let isLocal = { (file: FileChange) in
            allLocal || local.contains(file.path) || file.previousPath.map(local.contains) == true
        }
        uncommitted = files.filter(isLocal)
        committed = files.filter { !isLocal($0) }
        self.base = base
        self.commit = commit
        self.truncated = truncated
    }

    public static func demo() {
        func patch(_ paths: String...) -> String {
            paths.map { "diff --git a/\($0) b/\($0)\n--- a/\($0)\n+++ b/\($0)\n@@ -1 +1 @@\n-x\n+y\n" }.joined()
        }
        // The bug: a pushed PR, clean worktree. The whole patch is committed.
        let pr = SessionDiff(patch: patch("a.go", "b.go"), base: "origin/release/202645", commit: "c",
                             truncated: false, uncommittedPaths: [])
        assert(pr.uncommitted.isEmpty && pr.committed.map(\.path) == ["a.go", "b.go"])

        let mixed = SessionDiff(patch: patch("a.go", "b.go", "c.go"), base: "main", commit: "c",
                                truncated: false, uncommittedPaths: ["c.go", "a.go"])
        assert(mixed.uncommitted.map(\.path) == ["a.go", "c.go"] && mixed.committed.map(\.path) == ["b.go"])
        assert(mixed.files.map(\.path) == ["a.go", "c.go", "b.go"], "the page follows the list's order")

        let renamed = SessionDiff(
            patch: "diff --git a/old.go b/new.go\nsimilarity index 100%\nrename from old.go\nrename to new.go\n",
            base: "main", commit: "c", truncated: false, uncommittedPaths: ["new.go"])
        assert(renamed.uncommitted.map(\.path) == ["new.go"] && renamed.committed.isEmpty,
               "a rename is listed under its new name")
        // The core lists both names of a move; the old name alone is enough to mark it.
        let moved = SessionDiff(
            patch: "diff --git a/old.go b/new.go\nsimilarity index 100%\nrename from old.go\nrename to new.go\n",
            base: "main", commit: "c", truncated: false, uncommittedPaths: ["old.go"])
        assert(moved.uncommitted.map(\.path) == ["new.go"] && moved.committed.isEmpty,
               "a move is local when either of its names is listed")

        // Names the patch has no section for (cut by the cap, reverted to base)
        // add no rows: the sections are the parsed files, not the list.
        let extra = SessionDiff(patch: patch("a.go", "b.go"), base: "main", commit: "c", truncated: true,
                                uncommittedPaths: ["a.go", "cut.go", "reverted.go"])
        assert(extra.uncommitted.map(\.path) == ["a.go"] && extra.committed.map(\.path) == ["b.go"]
               && extra.files.count == 2)

        let fallback = SessionDiff(patch: patch("a.go"), base: "HEAD", commit: "c",
                                   truncated: false, uncommittedPaths: [])
        assert(fallback.uncommitted.map(\.path) == ["a.go"] && fallback.committed.isEmpty)
    }
}

/// The files of one session's diff already looked at, on the phone. Marked by
/// path *and* patch, so a file the agent edits again after you viewed it comes
/// back unviewed — GitHub's rule, and the one that matters while an agent is
/// still working. Memory only: a relaunch starts the review over.
public struct ViewedFiles: Equatable, Sendable {
    private var marks: Set<String> = []

    public init() {}

    // `hashValue` is per-process, which is all an in-memory mark needs, and it
    // keeps a megabyte patch from being held twice.
    private static func mark(_ file: FileChange) -> String {
        "\(file.path)\u{0}\(file.patch?.hashValue ?? 0)"
    }

    /// The ids of `files` that are viewed as they stand now.
    public func ids(in files: [FileChange]) -> Set<FileChange.ID> {
        Set(files.filter { marks.contains(Self.mark($0)) }.map(\.id))
    }

    /// Replaces the marks with `ids`, taken at `files`' current patches. Marks
    /// for files no longer in the diff go too.
    public mutating func set(_ ids: Set<FileChange.ID>, in files: [FileChange]) {
        marks = Set(files.filter { ids.contains($0.id) }.map(Self.mark))
    }

    public static func demo() {
        func file(_ path: String, _ patch: String) -> FileChange {
            FileChange(path: path, status: .modified, additions: 1, deletions: 0, patch: patch)
        }
        let a = file("a.swift", "@@ -1 +1 @@\n+x"), b = file("b.swift", "@@ -1 +1 @@\n+y")
        var viewed = ViewedFiles()
        assert(viewed.ids(in: [a, b]).isEmpty)
        viewed.set(["a.swift"], in: [a, b])
        assert(viewed.ids(in: [a, b]) == ["a.swift"])
        // The agent edits a.swift again: it is unviewed, b is untouched.
        let a2 = file("a.swift", "@@ -1 +1 @@\n+z")
        assert(viewed.ids(in: [a2, b]).isEmpty)
        // A file that left the diff and came back unchanged is still viewed —
        // but setting from a list without it forgets it.
        assert(viewed.ids(in: [b, a]) == ["a.swift"])
        viewed.set([], in: [b])
        assert(viewed.ids(in: [a, b]).isEmpty)
    }
}

/// One-way flow, no exceptions:
///
///     MoomuxClient (unix socket) -> AppState -> Views
///
/// A single `@Observable` root store rather than a tree of view models. Views
/// read this and nothing else; nothing derived is stored in a view.
@MainActor
@Observable
public final class AppState {

    public enum Connection: Equatable {
        case connecting
        case connected
        case down(String)

        public var isDown: Bool { if case .down = self { return true }; return false }
    }

    // MARK: Server state

    /// The session list, **in the order the core served it**. Filtered here
    /// (by project, by archived, by search) and never sorted — the live-first
    /// tiebreak on top of the manual/recent-first order is the core's, so that
    /// two front ends cannot list the same project differently.
    public private(set) var sessions: [Session] = []
    /// Session id → everything derived about it: effective state (tmux
    /// liveness already folded in), label, quip, recovered first prompt, git
    /// and PR status. Replaced wholesale on every snapshot — it is absolute
    /// state, not a delta, and no longer a per-agent partial to merge.
    public private(set) var views: [Session.ID: SessionView] = [:]
    /// When this client first saw each session in its current state. The wire
    /// carries no such timestamp, so it is local: a launch counts as entering.
    @ObservationIgnored private var stateSince: [Session.ID: (state: AgentState, at: Date)] = [:]
    /// Project name → its sessions laid out as display rows, folder headers
    /// spliced in — `sessionview.Rows`, derived once in the core. Empty until
    /// the first snapshot, and empty from a core older than folders; both are
    /// what `layout(of:)`'s fallback covers.
    public private(set) var rows: [String: [Row]] = [:]
    /// The same sessions laid out folder-first — `sessionview.FolderRows`, one
    /// flat list across every project. Empty from a core that predates it,
    /// which is what `folderView` checks before switching the sidebar over.
    public private(set) var folderRows: [FolderRow] = []
    /// Claude's quota, off the snapshot. Nil until a core that serves it says
    /// something worth drawing — and from one on a Mac with no agent-usage,
    /// forever.
    public private(set) var usage: Usage?
    public private(set) var codexUsage: Usage?
    public var showFreeQuota: Bool = UserDefaults.standard.bool(forKey: "showFreeQuota") {
        didSet { UserDefaults.standard.set(showFreeQuota, forKey: "showFreeQuota") }
    }
    /// Why there is no usage, off the snapshot — Settings' "Claude usage" row.
    public private(set) var usageSetup: String?
    /// A newer release of this app than the one running, from GitHub. Mac
    /// only: the phone updates through TestFlight, not the cask.
    public private(set) var appUpdate: String?
    /// The same for the core, off the snapshot.
    public private(set) var coreUpdate: CoreUpdate?
    /// The core's release notes, off the snapshot.
    public private(set) var coreWhatsNew: CoreWhatsNew?
    public private(set) var config: Config?
    /// Which agents the core can launch, and what to offer in a model or
    /// thinking-level picker for each. Fetched at connect, then replaced by
    /// every snapshot that carries `agents`: the model lists come from
    /// agent-usage's `models.json` and change under a running core.
    public private(set) var agentOptions: [AgentOption] = []
    /// The core's color palettes, fetched once for the same reason. Empty
    /// until `Themes` answers — `palette` is nil then, and the views fall
    /// back to SwiftUI's own semantic colors, which is what "default"
    /// encodes anyway.
    public private(set) var themes: [ThemePalette] = []
    /// Fresh worktree state and change counts, by session id, for sessions
    /// that have been looked at. The snapshot already carries dirty/unpushed
    /// for every row — this is the *on-demand* version: the delete dialog's
    /// guard before removing a worktree, and the file/commit counts the detail
    /// pane shows. Two shell-outs per entry, so it is fetched on selection
    /// rather than polled.
    public private(set) var statuses: [Session.ID: MoomuxClient.SessionStatus] = [:]
    /// When each `statuses` entry was fetched. An entry older than
    /// `statusTTL` stops overriding the snapshot's badges, which keep moving.
    /// Unobserved: a refetch that changes nothing would otherwise redraw every
    /// row every `selectedStatusRefresh`. A changed answer redraws via `statuses`.
    @ObservationIgnored private var statusFetchedAt: [Session.ID: Date] = [:]
    /// Just past the core's own ~1 minute git cache: long enough to beat the
    /// snapshot after a commit, short enough that a stale answer cannot outlive it.
    static let statusTTL: TimeInterval = 75
    /// How often the selected session's status is refetched on the snapshot
    /// tick: well inside `statusTTL`, so its badge never falls back mid-view.
    static let selectedStatusRefresh: TimeInterval = 30
    @ObservationIgnored private var statusInFlight: Set<Session.ID> = []
    /// Sessions whose last status fetch failed. The delete dialog says so
    /// instead of "Checking…" for ever; a good answer clears it.
    public private(set) var statusFailed: Set<Session.ID> = []
    /// Sessions attached while parked, until a snapshot has shown them live
    /// once. A snapshot older than the revive still says parked, and `adopt`
    /// would tear the new pane down off it.
    @ObservationIgnored var reviving: Set<Session.ID> = []
    /// Set by `stop()`: a refresh a write started before it must not land.
    @ObservationIgnored private var stopped = false
    /// `Diff`, split into files, for sessions whose changes have been opened.
    /// Fetched on open and on pull-to-refresh, never polled: each one is a
    /// `git diff` on the core. nil inside means "not a git repo", which is not
    /// the same as a clean worktree's empty list.
    public private(set) var diffs: [Session.ID: SessionDiff?] = [:]
    /// The last `Diff` call's error per session, cleared by a success. Without
    /// it a failed first load leaves `diffs` empty, which reads as loading.
    public private(set) var diffErrors: [Session.ID: String] = [:]
    /// What the phone's Changes screen has marked as looked at, per session.
    public var viewedFiles: [Session.ID: ViewedFiles] = [:]

    public private(set) var connection: Connection = .connecting
    /// Set when the status stream drops. Without it the last states keep
    /// rendering, which reads as live rather than frozen.
    public private(set) var statusError: String?

    // MARK: UI state

    /// Picking one session — a click, ⌘↓, a banner — ends a multi-selection.
    public var selectedSessionID: Session.ID? {
        didSet { if !marked.isEmpty { marked = [] } }
    }
    /// The session whose pane is on the phone's screen, if one is. `Notifier`
    /// reads it for the Mac's rule — no banner for what you are already
    /// looking at — since on the phone the selection is navigation, not
    /// focus. Ignored for observation: nothing draws from it.
    @ObservationIgnored public var paneOnScreen: Session.ID?
    public var showArchived = false
    /// The sidebar's search field. Non-empty, it replaces `showArchived` as
    /// what the list shows — see `listedSessions`.
    public var searchQuery = ""
    /// Set to put the keyboard in the search field; the field clears it once
    /// focused, so the menu item works again when focus is already there.
    /// A flag the view consumes rather than a counter it watches: a hidden
    /// right-hand list mounts in the same update that asks for focus, and a
    /// view that mounts with the new value never sees it change.
    /// `@FocusState` lives in the view.
    public var searchFocusPending = false

    public func focusSearch() {
        // A hidden right-hand list is out of the view tree, search field and all.
        if sidebarOnRight { sidebarShown = true }
        searchFocusPending = true
    }
    /// Replace the detail column with a read-only snapshot of every live
    /// session. Snapshots and not clients: an attached client sizes the shared
    /// tmux window for everyone, so a grid of six would letterbox six real
    /// sessions. Clicking a tile selects it; Attach is still the full-size,
    /// deliberate thing. No snapshot text lives in the store — see `SessionGrid`.
    public var showGrid = false
    /// What the last action that has no session to belong to had to say.
    /// Front ends clear it when the selection moves.
    public var hint: String?
    /// What the last action *on each session* had to say — a create's
    /// userscript warnings or a first prompt that did not land, a review, a
    /// revive. Keyed by session so it survives the selection moving: a create
    /// selects the session it made, and a single `hint` cleared on selection
    /// change was losing exactly that warning.
    public var sessionHints: [Session.ID: String] = [:]
    /// A mutation the server refused, until the user dismisses it. See
    /// `failed(_:_:)` for why this is not `connection`.
    public var actionError: String?
    /// A create the core refused, with the form exactly as it was sent, until
    /// a New Session sheet takes it back (`openNewSessionForm`). The sheet has
    /// closed by the time the answer arrives, and its `@State` with it — this
    /// is what keeps a long prompt and every other field from going too.
    public var failedCreate: FailedCreate?
    /// What a write is doing, while it does it. Only `create` takes long
    /// enough to matter, but every mutation reports here so nothing has to
    /// hold a sheet open waiting for one. Rendered by `ConnectionBadge`.
    public private(set) var busy: String?
    /// Which modal form is up. Presentation state lives on the store rather
    /// than in a view because the Session menu has to open these too, and views
    /// read AppState and nothing else.
    public enum Sheet: Identifiable, Hashable {
        case create
        /// Name, agent and the dangerous flag together — `internal/tui`'s
        /// edit-session form is one dialog over the same three fields, and
        /// `RenameSession` no-ops on an unchanged name, so there is nothing to
        /// gain from splitting them into two sheets and two shortcuts.
        case edit(Session)
        case tags(Session)
        /// A new folder — and, when it was opened from a session's own menu,
        /// the sessions to file into it. `SetSessionFolder` creates a folder on
        /// first use, so that is one call rather than two. No project: the
        /// namespace is global.
        case newFolder(assign: [Session])
        case renameFolder(name: String)
        /// A ticket or PR, in an in-app web view. The link string and not a
        /// URL: the "Open Externally" button re-resolves it so an Asana link
        /// or Linear one still reaches its desktop app.
        case web(String)
        /// Settings *and* project management, on two tabs.
        ///
        /// The project add/edit form is deliberately not a case here: it is
        /// opened from inside this sheet, and one `.sheet(item:)` modifier can
        /// only present one thing — a nested form needs its own presentation on
        /// the settings sheet itself. Which also means there is exactly one
        /// place projects are managed from, and one host for the dialogs that
        /// managing them raises.
        case settings
        /// Help shows the available history; the upgrade sheet shows unseen notes.
        case whatsNew(history: Bool)
        case acknowledgements
        public var id: Self { self }
    }
    public var sheet: Sheet?
    /// The session the delete confirmation is asking about. Its own field, not
    /// a `Sheet` case: an alert is not a sheet and cannot share the modifier.
    /// Set it through `askDelete(_:)` rather than directly, or the unsaved-work
    /// step below is skipped.
    public var pendingDelete: Session?
    /// The folder whose Delete is awaiting confirmation (both apps' header menus).
    public var pendingFolderDelete: String?

    /// Sessions picked for one batch delete: the Mac sidebar's multi-selection,
    /// the phone's Select mode. It can hold a protected session; the batch
    /// leaves those out and says so (`batchSkipped`).
    public var marked: Set<Session.ID> = []
    /// The batch the delete sheet is asking about, in store order. nil while
    /// the sheet is closed. Set it through `askDeleteMarked()`.
    public var pendingBatchDelete: [Session.ID]?
    /// Which of the pending batch have had their fresh check answered —
    /// successfully or not. A failed check stays out of `statuses`, so
    /// `statuses` alone cannot say when checking is over.
    public private(set) var batchChecked: Set<Session.ID> = []
    /// The checks that failed. A failure leaves `statuses` as it was, so an
    /// older, clean status would otherwise stand in for the check.
    public private(set) var batchFailed: Set<Session.ID> = []
    /// A confirmed batch. `listedSessions` hides these at once instead of one
    /// row per finished delete (the TUI's `deleting`, for the same reason: 59
    /// sessions trickling out one by one).
    public private(set) var deleting: Set<Session.ID> = []

    /// The project the remove confirmation is asking about. Same reason.
    public var pendingProjectDelete: String?

    /// A project whose repo path turned out not to be a git repository. Not an
    /// error — a question, and these are its two answers (`initProject` /
    /// `addPlainProject`), which is exactly what the TUI's init-choice dialog
    /// asks. Carries the form's own `Project` so answering does not need the
    /// sheet to still be open.
    public struct PendingProject: Identifiable, Hashable, Sendable {
        public let name: String
        public let project: Project
        public var id: String { name }
    }
    public var pendingProjectInit: PendingProject?

    /// Sessions the app has attached to, pinned at `attach(_:)` time rather
    /// than view-local `@State` so switching the sidebar selection away and
    /// back shows the terminal again immediately — see `attach(_:)`/`detach(_:)`.
    public private(set) var attachedSessions: Set<Session.ID> = []

    /// The actual tmux clients kept running in the background for attached
    /// sessions that aren't the one on screen, so switching back to one is
    /// instant instead of a fresh forkpty. `plainDelegates` exists because
    /// `AppTerminalView.delegate` is `weak`: without something else retaining
    /// the delegate, a client that exits while backgrounded has nobody to tell.
    ///
    /// Typed as libghostty's own `AppTerminalView` rather than `TerminalPane`'s
    /// subclass: the views live in the app target and this store is in the
    /// Kit, so the pool holds the dependency's type and `TerminalPane` casts
    /// on the way out. macOS-only, because `AppTerminalView` is the AppKit
    /// half of the package — a phone attaches through the in-memory backend
    /// instead, which pools nothing.
    #if os(macOS)
    @ObservationIgnored public var plainPanes: [Session.ID: AppTerminalView] = [:]
    @ObservationIgnored public var plainDelegates: [Session.ID: any TerminalSurfaceViewDelegate] = [:]
    #endif

    /// The one libghostty runtime: config, the `ghostty_app_t` behind it, and
    /// the wakeup fan-out every surface shares. One per process, so the
    /// attached pane and every grid tile answer to the same config.
    ///
    /// Built lazily rather than in `init` because creating it initialises the
    /// ghostty C runtime, and `--selftest` runs in a binary that never draws a
    /// terminal — see `SelfTest`.
    /// The runtime itself, kept off the store: libghostty-spm publishes no
    /// `free()`, so a second `AppState` — which only the phone makes, one per
    /// Disconnect → Connect — would strand the first one's `ghostty_app_t`
    /// rather than replace it. "One per process" is the rule; this is what
    /// enforces it.
    @ObservationIgnored private static var runtime: TerminalController?

    @ObservationIgnored public private(set) lazy var terminalController: TerminalController = {
        // Narrowing is skipped along with the build, so a reused runtime
        // reports no dropped lines. Only the Mac shows that list, and only the
        // phone ever gets here twice.
        if let runtime = Self.runtime { return runtime }
        // One `.generated` source rather than two branches: the user's ghostty
        // config files concatenated in ghostty's own load order, then this
        // app's keybinds last so they win. An empty `TerminalTheme` is not a
        // detail — the controller layers `theme` *on top of* the base config,
        // and `TerminalTheme.default` is a full Afterglow/Alabaster palette
        // that would silently overwrite every colour the config just set.
        // `terminalConfiguration` is left empty for the same reason: with both
        // empty the controller uses the base verbatim instead of re-rendering.
        let controller = TerminalController(
            configSource: .generated(Self.paneConfig()),
            theme: TerminalTheme(light: TerminalConfiguration(), dark: TerminalConfiguration())
        )
        // `prepareConfig` rejects a config on *any* diagnostic — it does not
        // load it without the bad line — so one `theme = <something we did not
        // vendor>` costs the user every colour, font and setting they wrote.
        // Only on that path, drop the lines ghostty refuses and keep the rest.
        if controller.lastConfigurationIssue != nil {
            let (kept, dropped) = Self.narrowedConfig(Self.paneConfig()) {
                controller.updateConfigSource(.generated($0))
            }
            paneConfigDropped = dropped
            _ = controller.updateConfigSource(.generated(kept))
        }
        Self.runtime = controller
        return controller
    }()

    /// Lines of the user's ghostty config that ghostty refused, dropped so the
    /// rest of it could load. Shown in Settings → Terminal; empty is the
    /// normal case. Reading it builds the controller, because that is when the
    /// narrowing happens.
    public var paneConfigDropped: [String] {
        get { _ = terminalController; return _paneConfigDropped }
        set { _paneConfigDropped = newValue }
    }

    @ObservationIgnored private var _paneConfigDropped: [String] = []

    /// The longest prefix-preserving subset of `text` that ghostty accepts,
    /// and the directives left out to get there.
    ///
    /// Line by line rather than by bisection: `accepts` is the whole cost and a
    /// config is tens of lines, so the clever version saves milliseconds on a
    /// path that only runs when the config was already broken. Blank and
    /// comment lines are kept without asking — they cannot be the diagnostic,
    /// and re-parsing for each of them is the one thing that would make this
    /// slow enough to notice.
    ///
    /// ponytail: O(n²) parsing, n = config lines. Bisect if a 1000-line config
    /// ever shows up.
    nonisolated static func narrowedConfig(
        _ text: String,
        accepts: (String) -> Bool
    ) -> (kept: String, dropped: [String]) {
        var kept: [String] = []
        var dropped: [String] = []
        for line in text.components(separatedBy: "\n") {
            let bare = line.trimmingCharacters(in: .whitespaces)
            if bare.isEmpty || bare.hasPrefix("#") {
                kept.append(line)
            } else if accepts((kept + [line]).joined(separator: "\n")) {
                kept.append(line)
            } else {
                dropped.append(bare)
            }
        }
        return (kept.joined(separator: "\n"), dropped)
    }

    /// The ghostty config text every pane and tile is built from: whatever the
    /// user's own config files say, then this app's keybinds.
    ///
    /// ponytail: the files' *text* is concatenated and handed over as one
    /// generated config, which is the only shape that both honours several
    /// files and gets the keybinds in last. Two ceilings, both inherent to the
    /// dependency rather than to this: a `config-file =` include is ignored
    /// (libghostty-spm only ever calls `ghostty_config_load_file`, never
    /// `ghostty_config_load_recursive_files`, so includes never resolve however
    /// the config is loaded), and a directive naming a path relative to the
    /// config — `theme = mine` looking for a sibling `themes/` — resolves
    /// against the generated file's own directory instead. The upgrade is a
    /// package that layers configs or calls the recursive loader.
    nonisolated static func paneConfig(files: [String] = ghosttyConfigPaths(),
                           served: String? = servedGhosttyConfig,
                           read: (String) -> String? = {
                               try? String(contentsOfFile: $0, encoding: .utf8)
                           }) -> String {
        // The core's copy of the config first: that is the phone's only way
        // to its user's Ghostty settings, and a Mac never asks for it.
        let user = (served.map { [$0] } ?? files.compactMap(read)).filter { !$0.isEmpty }
        // No config anywhere: a dark pane, matching what this app looked like
        // before it read one. Colours only — no 16-entry palette, because
        // ghostty's own default is better than a hand-copied table and a
        // machine with no ghostty config has expressed no opinion about it.
        let base = user.isEmpty ? [Self.builtInPaneConfig.rendered] : user
        #if os(iOS)
        // Phone-only, and appended after the user's config for the same reason
        // the keybinds are: a pane held at arm's length needs air that a
        // desktop config never asked for.
        return (base + [Self.phonePaneConfig.rendered, Self.paneKeybinds.rendered])
            .joined(separator: "\n") + "\n"
        #else
        return (base + [Self.paneKeybinds.rendered]).joined(separator: "\n") + "\n"
        #endif
    }

    /// The core machine's Ghostty config (`GhosttyConfig`), with its theme
    /// names pointed at this bundle's copies. Static beside `runtime`, because
    /// the runtime is one per process and outlives a Disconnect.
    nonisolated(unsafe) static var servedGhosttyConfig: String?

    /// Bumped when a served config lands on a runtime that already drew a
    /// pane, which a pane uses as its identity so it picks the config up.
    public private(set) var paneConfigGeneration = 0

    /// Asked once per connect, on the phone only: the Mac reads the same files
    /// straight off its own disk. Retried until the core answers, like the
    /// themes table; an older core that does not know the method answers nil,
    /// and the built-in look stays.
    private func loadGhosttyConfig() async {
        #if os(iOS)
        while !Task.isCancelled {
            // `do`, not `try?`: that would flatten "the core has no such
            // method" (nil) into "the call failed", and stop retrying a core
            // that is merely not up yet.
            let answer: String?
            do {
                answer = try await withoutBlockingTheUI { [client] in try client.ghosttyConfig() }
            } catch {
                try? await Task.sleep(for: .seconds(2))
                continue
            }
            guard let served = answer, !served.isEmpty else { return }
            let themes = Bundle.main.url(forResource: "ghostty-themes", withExtension: nil)?.path
            let text = themes.map { dir in
                Self.localizedThemes(served, dir: dir) { FileManager.default.fileExists(atPath: $0) }
            } ?? served
            guard text != Self.servedGhosttyConfig else { return }
            Self.servedGhosttyConfig = text
            // Built already — a pane opened before the answer landed (a tapped
            // notification at launch). An open surface is not reconfigured,
            // so the pane rebuilds on the bump: one reattach, once.
            if let runtime = Self.runtime {
                Self.load(Self.paneConfig(), into: runtime)
                paneConfigGeneration += 1
            }
            return
        }
        #endif
    }

    /// `theme = <name>` resolves under `GHOSTTY_RESOURCES_DIR/themes`, which
    /// the phone's resource bundle does not have. ghostty takes a path there
    /// just as well, so each name this bundle vendors becomes its absolute
    /// path. A `light:`/`dark:` pair keeps its prefixes; a name not vendored,
    /// or already a path, is left for narrowing to drop.
    nonisolated static func localizedThemes(_ text: String, dir: String,
                                            exists: (String) -> Bool) -> String {
        text.components(separatedBy: "\n").map { line in
            let parts = line.split(separator: "=", maxSplits: 1)
            guard parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "theme" else {
                return line
            }
            let values = parts[1].split(separator: ",").map { raw -> String in
                let value = raw.trimmingCharacters(in: .whitespaces)
                let (prefix, name): (String, String) = {
                    for p in ["light:", "dark:"] where value.hasPrefix(p) { return (p, String(value.dropFirst(p.count))) }
                    return ("", value)
                }()
                let path = dir + "/" + name
                return !name.isEmpty && !name.hasPrefix("/") && exists(path) ? prefix + path : value
            }
            return "theme = " + values.joined(separator: ",")
        }.joined(separator: "\n")
    }

    /// The narrowing `terminalController` does on a first load, for a config
    /// that changed under a runtime that already exists.
    private static func load(_ text: String, into controller: TerminalController) {
        if !controller.updateConfigSource(.generated(text)) || controller.lastConfigurationIssue != nil {
            let (kept, _) = narrowedConfig(text) { controller.updateConfigSource(.generated($0)) }
            _ = controller.updateConfigSource(.generated(kept))
        }
    }

    nonisolated private static let builtInPaneConfig = TerminalConfiguration(startingFrom: .default) {
        $0.withBackground("1a1b26")
        $0.withForeground("c0cbf4")
        // A Nerd Font so powerline/devicon glyphs in prompts and statuslines
        // render as icons rather than tofu. ghostty falls back on its own if
        // the family isn't installed.
        $0.withFontFamily("Hack Nerd Font Mono")
        $0.withFontSize(12)
    }

    /// Breathing room for a pane you hold in one hand.
    ///
    /// Padding, because a terminal drawn to the very edge of a phone reads as
    /// broken rather than dense, and the leading column sits under the screen
    /// curvature. `adjust-cell-height` because at phone sizes the default
    /// leading is tight enough to make wrapped prose hard to track across.
    /// Both are ghostty keys, so an old ghostty that does not know them loses
    /// only these lines — `narrowedConfig` re-offers the config a line at a
    /// time and Settings lists what was dropped.
    nonisolated private static let phonePaneConfig = TerminalConfiguration { builder in
        builder.withCustom("window-padding-x", "8")
        builder.withCustom("window-padding-y", "6")
        builder.withCustom("adjust-cell-height", "14%")
    }

    /// The app owns ⌘-shortcuts; ghostty owns none of them.
    ///
    /// ghostty ships a full set of its own keybinds, and a focused surface eats
    /// them before AppKit's menu ever sees the event. Measured: with a pane
    /// focused, ⌘, opened nothing at all — ghostty's `open_config` swallowed it
    /// — while the same keystroke with the sidebar focused opened Settings. Its
    /// ⌘T, ⌘N and ⌘W would have gone the same way, all of them actions this app
    /// either owns or does not have.
    ///
    /// So: `keybind = clear` drops the lot, then the handful a terminal is
    /// genuinely expected to answer are put back. Rendered *after* the user's
    /// own config, so a `keybind` they set is cleared too — deliberate, since
    /// the alternative is a menu item that silently does nothing depending on
    /// where focus happens to be.
    ///
    /// `clipboard-paste-protection` is deliberately *not* set here. It stays at
    /// ghostty's default (on) and `TerminalPane.Coordinator` answers the
    /// confirmation it raises — allowing the ⌘V the user just pressed and
    /// refusing a program's OSC 52. Turning the flag off would reach the same
    /// place today while moving the decision into a config line, where the
    /// reasoning cannot live and a future dialog could not hook in.
    nonisolated private static let paneKeybinds = TerminalConfiguration { builder in
        builder.withCustom("keybind", "clear")
        builder.withCustom("keybind", "super+c=copy_to_clipboard")
        builder.withCustom("keybind", "super+v=paste_from_clipboard")
        builder.withCustom("keybind", "super+a=select_all")
        // A program's OSC 52 read must reach `TerminalPane`'s confirmation
        // delegate (which refuses it), however the user's own config, or the
        // one a core serves the phone, sets this. The package's bridge always
        // completes a read with `confirmed: false` and libghostty decides from
        // this option, so `allow` would skip the delegate entirely.
        // `clipboard-write` stays alone: `ask` would also refuse tmux
        // copy-mode's own copies.
        builder.withCustom("clipboard-read", "ask")
        // Zoom, ghostty's own defaults put back verbatim. A fixed pane font on
        // a large display is unreadable, and this is the one place the size can
        // be changed at all — there is deliberately no font setting (the user's
        // ghostty config owns it), so ⌘+/⌘-/⌘0 is the whole feature. ghostty
        // re-derives the grid and the pty size from it, so tmux follows.
        builder.withCustom("keybind", "super+equal=increase_font_size:1")
        builder.withCustom("keybind", "super+plus=increase_font_size:1")
        builder.withCustom("keybind", "super+minus=decrease_font_size:1")
        builder.withCustom("keybind", "super+zero=reset_font_size")
    }

    /// Every ghostty config file that exists, in the order ghostty loads them.
    ///
    /// All of them, not the first: ghostty loads each in turn and lets the
    /// later ones override, and it looks for **two** names per directory — the
    /// legacy `config` and then `config.ghostty`, which is the current one
    /// (`Config.loadDefaultFiles`). Checking only `config` and taking the first
    /// hit got both halves wrong: it misses a `config.ghostty` entirely — the
    /// only ghostty config on this machine is one — and where two exist it
    /// picks the one ghostty gives *lower* precedence.
    ///
    /// The filesystem probe is injected so `demo()` does not depend on what
    /// happens to be installed.
    nonisolated public static func ghosttyConfigPaths(
        home: String = NSHomeDirectory(),
        xdgConfigHome: String? = ProcessInfo.processInfo.environment["XDG_CONFIG_HOME"],
        isReadable: (String) -> Bool = { FileManager.default.isReadableFile(atPath: $0) }
    ) -> [String] {
        // One XDG directory, not both: `XDG_CONFIG_HOME` *replaces* `~/.config`
        // when set, it does not add to it.
        let xdg = (xdgConfigHome?.isEmpty == false ? xdgConfigHome! : "\(home)/.config")
            + "/ghostty"
        let appSupport = "\(home)/Library/Application Support/com.mitchellh.ghostty"
        return [xdg, appSupport]
            .flatMap { ["\($0)/config", "\($0)/config.ghostty"] }
            .filter(isReadable)
    }

    public nonisolated static func localizedThemesDemo() {
        let dir = "/app/ghostty-themes"
        let vendored: Set<String> = ["\(dir)/Nord", "\(dir)/Nord Light", "\(dir)/Dracula"]
        func run(_ text: String) -> String { localizedThemes(text, dir: dir) { vendored.contains($0) } }
        assert(run("theme = Nord") == "theme = /app/ghostty-themes/Nord")
        assert(run("theme=Dracula") == "theme = /app/ghostty-themes/Dracula", "no spaces round the =")
        assert(run("theme = Nord Light") == "theme = /app/ghostty-themes/Nord Light", "names carry spaces")
        assert(run("theme = light:Nord Light,dark:Nord")
               == "theme = light:/app/ghostty-themes/Nord Light,dark:/app/ghostty-themes/Nord")
        assert(run("theme = Not Vendored") == "theme = Not Vendored", "left for narrowing to drop")
        assert(run("theme = /abs/Mine") == "theme = /abs/Mine")
        assert(run("font-size = 13\ntheme = Nord\n") == "font-size = 13\ntheme = /app/ghostty-themes/Nord\n",
               "every other line untouched")
        assert(run("# theme = Nord") == "# theme = Nord", "a comment is not a directive")
        // The served text wins over files, and an empty one means none.
        assert(paneConfig(files: ["/a"], served: "font-size = 20", read: { _ in "font-size = 9" })
            .contains("font-size = 20"))
        assert(!paneConfig(files: ["/a"], served: "font-size = 20", read: { _ in "font-size = 9" })
            .contains("font-size = 9"))
        assert(paneConfig(files: [], served: "", read: { _ in nil }).contains("background = 1a1b26"),
               "an empty served config falls back to the built-in look")
        // `clipboard-read = ask` comes last, so it beats the user's and the served config.
        let cr = paneConfig(files: [], served: "clipboard-read = allow", read: { _ in nil })
        assert(cr.range(of: "clipboard-read = ask", options: .backwards)!.lowerBound
               > cr.range(of: "clipboard-read = allow")!.lowerBound, "clipboard-read ask must follow the user's")
        assert(!cr.contains("clipboard-write"), "clipboard-write stays the user's")
    }

    public nonisolated static func ghosttyConfigDemo() {
        let home = "/h"
        func paths(_ present: Set<String>, xdg: String? = nil) -> [String] {
            ghosttyConfigPaths(home: home, xdgConfigHome: xdg) { present.contains($0) }
        }
        assert(paths([]).isEmpty)
        // The current filename, which is the one that was being missed.
        assert(paths(["/h/.config/ghostty/config.ghostty"])
               == ["/h/.config/ghostty/config.ghostty"])
        // Legacy before current, XDG before Application Support: ghostty's
        // order, and later entries override earlier ones.
        assert(paths(["/h/.config/ghostty/config.ghostty", "/h/.config/ghostty/config"])
               == ["/h/.config/ghostty/config", "/h/.config/ghostty/config.ghostty"])
        assert(paths(["/h/Library/Application Support/com.mitchellh.ghostty/config.ghostty",
                      "/h/.config/ghostty/config"])
               == ["/h/.config/ghostty/config",
                   "/h/Library/Application Support/com.mitchellh.ghostty/config.ghostty"])
        // XDG_CONFIG_HOME replaces ~/.config rather than adding to it.
        assert(paths(["/h/.config/ghostty/config", "/x/ghostty/config"], xdg: "/x")
               == ["/x/ghostty/config"])
        assert(paths(["/h/.config/ghostty/config"], xdg: "") == ["/h/.config/ghostty/config"],
               "an empty XDG_CONFIG_HOME is unset, not a path")

        // The keybinds must come last, or ghostty keeps the user's binding and
        // the app's menu shortcuts stay swallowed.
        let text = paneConfig(files: ["/a", "/b"], read: { $0 == "/a" ? "font-size = 9" : "x = 1" })
        assert(text.hasPrefix("font-size = 9\nx = 1\n"), text)
        assert(text.range(of: "keybind = clear")!.lowerBound
               > text.range(of: "font-size = 9")!.lowerBound, text)
        // Nothing readable falls back to the built-in dark, still with keybinds.
        let fallback = paneConfig(files: [], read: { _ in nil })
        assert(fallback.contains("background = 1a1b26"), fallback)
        assert(fallback.contains("keybind = clear"), fallback)
        // An unreadable or empty file must not blank the fallback.
        assert(paneConfig(files: ["/a"], read: { _ in "" }).contains("background = 1a1b26"))

        // Narrowing: one bad directive costs that directive, not the config.
        // The stand-in for ghostty refuses any config mentioning `theme`.
        func accepts(_ text: String) -> Bool { !text.contains("theme") }
        let (kept, dropped) = narrowedConfig(
            "# a comment\ntheme = Nope\nfont-size = 9\n\nkeybind = clear\n",
            accepts: accepts
        )
        assert(dropped == ["theme = Nope"], "\(dropped)")
        assert(kept == "# a comment\nfont-size = 9\n\nkeybind = clear\n", kept)
        // A config ghostty already accepts comes back byte for byte.
        let fine = "font-size = 9\nkeybind = clear\n"
        assert(narrowedConfig(fine, accepts: accepts) == (fine, []))
        // Everything refused still yields a loadable (empty) config rather
        // than nil — the caller has nothing else to fall back to.
        assert(narrowedConfig("theme = a\ntheme = b\n", accepts: accepts)
               == ("", ["theme = a", "theme = b"]))
    }

    public let client: MoomuxClient
    /// Where the prompt draft and hidden agents are kept; selftests use their own suite.
    @ObservationIgnored private let defaults: UserDefaults

    private var tasks: [Task<Void, Never>] = []
    /// Whether the snapshot stream is currently delivering. It owns the
    /// session list while it is; the poll loop takes over when it is not (a
    /// core with no `Source`, or one that is simply down), which is the only
    /// reason a pull of `Sessions` still happens on a schedule at all.
    @ObservationIgnored private var streaming = false
    /// Whether the stream has answered at all yet — with a snapshot or with a
    /// failure. Until it has, empty `folderRows` means "not sent yet" rather
    /// than "core too old", and `folderView` must not fall back on it: the
    /// launch-time `Sessions` pull lands first and would draw project-first
    /// for a beat before the snapshot flips it.
    public private(set) var streamAnswered = false
    /// No view reads this, and `@Observable` fires on any assignment.
    @ObservationIgnored private var notifier: Notifier?
    /// Which computer this store talks to, for its banners and its share of
    /// the badge. The phone sets both; on the Mac, with one core, they stay
    /// empty and a banner is exactly what it always was.
    @ObservationIgnored public var notificationKey = ""
    /// Named on a banner when the phone has more than one computer.
    @ObservationIgnored public var computerName = ""

    public init(client: MoomuxClient = MoomuxClient(), defaults: UserDefaults = .standard) {
        self.client = client
        self.defaults = defaults
    }

    // MARK: Derived

    /// The core's `sessionview.View.State` — already the *effective* one, with
    /// tmux liveness folded in. Unknown only before the first snapshot, or for
    /// a session the core has no view for yet.
    public func state(for session: Session) -> AgentState {
        views[session.id]?.state ?? .unknown
    }

    /// The menu bar lists only sessions waiting on you, the longest-waiting first.
    public var menuBarSessions: [Session] {
        visibleSessions
            .filter { isAlive($0) && state(for: $0) == .needsInput }
            .sorted { (stateSince[$0.id]?.at ?? .distantFuture) < (stateSince[$1.id]?.at ?? .distantFuture) }
    }

    public func quip(for session: Session) -> String? {
        views[session.id]?.quip
    }

    /// What to *call* a session's state. The core serves the wording
    /// (`sessionview.Label`) so both front ends say the same thing about the
    /// same session; `AgentState.label` is only the fallback for before the
    /// first snapshot, when there is nothing served to say.
    public func label(for session: Session) -> String {
        let served = views[session.id]?.label ?? ""
        return served.isEmpty ? state(for: session).label : served
    }

    /// The row's ± / ↑ badges: the snapshot's git status normally, and the
    /// fresher on-demand answer for a session that has been looked at.
    ///
    /// The core caches git status for about a minute (jittered), so without
    /// this a session whose pane just committed and pushed shows "clean" in
    /// the detail pane and a dirty badge on its own row for up to another
    /// minute. nil means nobody could tell — draw nothing, which is not the
    /// same as clean.
    public func gitBadges(for session: Session, now: Date = Date()) -> (dirty: Bool, unpushed: Bool)? {
        if let fresh = statuses[session.id], fresh.known,
           let at = statusFetchedAt[session.id], now.timeIntervalSince(at) < Self.statusTTL {
            return (fresh.dirty, fresh.unpushed)
        }
        guard let view = views[session.id], view.gitOK else { return nil }
        return (view.dirty, view.unpushed)
    }

    /// The first prompt the core recovered (from the agent's own logs, for a
    /// session moomux did not start), falling back to the stored one — which is
    /// all there is before the first snapshot.
    public func prompt(for session: Session) -> String {
        let recovered = views[session.id]?.prompt ?? ""
        return recovered.isEmpty ? (session.prompt ?? "") : recovered
    }

    /// Parked *is* "its tmux session is gone" — the core does that join now,
    /// so this is a reading of the state rather than a second poll to correlate
    /// against it.
    public func isAlive(_ session: Session) -> Bool {
        guard let state = views[session.id]?.state else { return false }
        return state != .parked
    }

    /// `review(_:)` needs a live tmux session to add a window to, and something
    /// to diff. A no-worktree git project still diffs fine, so the predicate is
    /// `isPlain` and not `usesWorktree`.
    public func canReview(_ session: Session) -> Bool {
        isAlive(session) && config?.projects[session.project]?.isPlain != true
    }

    /// The native diff needs git, not tmux, so unlike `canReview` a parked
    /// session qualifies — looking at a diff never relaunches an agent.
    public func canDiff(_ session: Session) -> Bool {
        config?.projects[session.project]?.isPlain != true
    }

    /// Splitting happens off the main actor too: `files(fromGitDiff:)` walks
    /// every line of a patch that can be megabytes.
    public func loadDiff(_ id: Session.ID) async {
        do {
            let diff = try await withoutBlockingTheUI { [client] in
                try client.diff(id: id).map {
                    SessionDiff(patch: $0.patch, base: $0.base, commit: $0.commit, truncated: $0.truncated,
                                uncommittedPaths: $0.uncommitted)
                }
            }
            diffs[id] = .some(diff)
            diffErrors[id] = nil
        } catch {
            diffErrors[id] = error.localizedDescription
            if diffs[id] == nil { return }
            failed("Loading the diff", error)
        }
    }

    /// One changed file whole on each side of the session's diff, for a
    /// preview that renders the document rather than the patch; nil for the
    /// side a new or deleted file does not have. "Before" is read at the
    /// commit the loaded patch was taken against, so the two cannot disagree.
    public func revisions(of file: FileChange, in id: Session.ID) async throws -> (before: String?, after: String?) {
        let commit = (diffs[id] ?? nil)?.commit ?? ""
        let path = file.previousPath ?? file.path
        let before: Data? = if file.status == .added { nil } else {
            try await withoutBlockingTheUI { [client] in try client.readBaseFile(id: id, path: path, commit: commit) }
        }
        let after: String? = if file.status == .removed { nil } else { try await worktreeFile(file.path, in: id) }
        return (before.map { String(decoding: $0, as: UTF8.self) }, after)
    }

    /// A file's text as it is in the worktree now — the diff's new side.
    /// Absolute, because `ReadFile` tries a relative path against the pane's
    /// directory first, where the same relative name can be another file.
    public func worktreeFile(_ path: String, in id: Session.ID) async throws -> String? {
        guard let root = session(id: id)?.worktreePath, !root.isEmpty else { return nil }
        let full = (root as NSString).appendingPathComponent(path)
        let data = try await withoutBlockingTheUI { [client] in try client.readFile(id: id, path: full).data }
        return String(decoding: data, as: UTF8.self)
    }

    /// Sessions the user should look at. The menu bar's whole reason to exist.
    public var needsInputCount: Int {
        visibleSessions.filter { state(for: $0) == .needsInput }.count
    }

    /// The working set: every session not archived. The Archived toggle does
    /// not widen this — the menu bar, the grid and the Dock badge are about
    /// what you are working on, whichever list the sidebar is showing.
    public var visibleSessions: [Session] {
        sessions.filter { !$0.archived }
    }

    /// What the sidebar lists: the working set normally, *only* the archived
    /// sessions while the Archived toggle is on — a list of its own rather
    /// than archived rows mixed back into the live ones — and while a search
    /// is running every session whose name matches, **archived ones
    /// included**, whatever the Archived toggle says. `internal/tui`'s
    /// `matchSessions` runs over the whole store for the same reason: the
    /// session you cannot remember is disproportionately likely to be one you
    /// archived and forgot.
    public var listedSessions: [Session] {
        let listed = AppState.matchSessions(
            searching ? sessions : showArchived ? sessions.filter(\.archived) : visibleSessions,
            query: searchQuery)
        return deleting.isEmpty ? listed : listed.filter { !deleting.contains($0.id) }
    }

    public var searching: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// `internal/tui/search.go`'s `matchSessions`: case-insensitive substring
    /// against the name and nothing else. Not the branch, not the project, not
    /// the prompt — the TUI settled on names, and a front end that quietly
    /// matched more would rank differently for the same typing.
    nonisolated static func matchSessions(_ all: [Session], query: String) -> [Session] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else { return all }
        return all.filter { $0.name.lowercased().contains(query) }
    }

    /// The session behind an id, from *every* session rather than the visible
    /// slice: a search can select an archived row, and the detail pane and the
    /// Session menu both have to keep working on it.
    public func session(id: Session.ID?) -> Session? {
        guard let id else { return nil }
        return sessions.first { $0.id == id }
    }

    /// Project name → its sessions, in the order the server returned them
    /// (which is the user's manual ordering), projects in config order.
    public var sessionsByProject: [(project: String, sessions: [Session])] {
        let grouped = Dictionary(grouping: listedSessions, by: \.project)
        let ordered = config?.orderedProjectNames ?? []
        let known = Set(ordered)
        return (ordered + grouped.keys.filter { !known.contains($0) }.sorted())
            .compactMap { name in
                guard let sessions = grouped[name], !sessions.isEmpty else { return nil }
                return (name, sessions)
            }
    }

    /// The glyph to draw for a project: its own if it set one, otherwise the
    /// core's deterministic palette pick — which is what the TUI draws, and
    /// what this app drew *nothing* for until the core served the table
    /// (`config.ProjectEmojiPalette` is a Go table, and a copy here would be a
    /// second one to drift).
    public func emoji(for project: String) -> String? {
        if let own = config?.projects[project]?.emoji, !own.isEmpty { return own }
        return projectEmoji[project]
    }

    /// Project name → its effective emoji, straight off the `Config` response.
    /// Empty from a core too old to send it.
    public private(set) var projectEmoji: [String: String] = [:]

    /// `emoji(for:)` as the session list draws it — nil while the user has
    /// turned the list's emoji off.
    public func listEmoji(for project: String) -> String? {
        showProjectEmoji ? emoji(for: project) : nil
    }

    /// The same for the menu bar's waiting sessions, behind its own switch.
    public func menuBarEmoji(for project: String) -> String? {
        showMenuBarEmoji ? emoji(for: project) : nil
    }

    /// A search must never be answered by a section the user cannot see, so
    /// collapsing is ignored while there is a query — same reason search
    /// matches archived sessions whatever the Archived toggle says.
    public func projectExpanded(_ name: String) -> Bool {
        searching ? true : config?.projects[name]?.collapsed != true
    }

    /// Collapse is config, not a local preference — `SetProjectCollapsed`
    /// exists precisely for a front end that renders projects as a tree, so the
    /// choice survives a restart and reads the same everywhere. Applied here
    /// first because the round trip is visible on a chevron.
    public func setProject(_ name: String, expanded: Bool) {
        applyProjectCollapsed(name, !expanded)
        mutate(expanded ? "Expand" : "Collapse") {
            try $0.setProjectCollapsed(project: name, !expanded)
            return nil
        }
    }

    /// The optimistic half of `setProject`, on its own so the checks can drive
    /// it without a socket.
    func applyProjectCollapsed(_ name: String, _ collapsed: Bool) {
        config?.projects[name]?.collapsed = collapsed
    }

    /// The rows a project shows: all of them when expanded, none when
    /// collapsed. Not even the selected session's: a collapsed header with a
    /// row still under it reads as the collapse not having worked. Its
    /// terminal stays on screen either way.
    public func shownSessions(of project: String, in sessions: [Session]) -> [Session] {
        projectExpanded(project) ? sessions : []
    }

    /// The core's layout for a project, or one loose row per session when it
    /// has not sent one — an older core, or the pull path, which answers with
    /// sessions and no rows.
    public func layout(of project: String, in sessions: [Session]) -> [Row] {
        rows[project] ?? sessions.map { Row(id: $0.id) }
    }

    /// What the sidebar draws under a project header: the core's row layout,
    /// filtered to this window's view. A collapsed project shows no rows.
    public func sidebarRows(of project: String, in sessions: [Session]) -> [Layout.SidebarRow] {
        guard projectExpanded(project) else { return [] }
        return Layout.rows(layout(of: project, in: allSessions(of: project)),
                           shown: shownSessions(of: project, in: sessions), searching: searching)
    }

    /// What the project-first sidebar draws, both apps: each project's header,
    /// then its `sidebarRows`, in one flat list (see `Layout.ProjectFirstRow`).
    public var projectFirstRows: [Layout.ProjectFirstRow] {
        sessionsByProject.flatMap { group in
            [Layout.ProjectFirstRow.project(group.project, hidden: group.sessions.count
                - shownSessions(of: group.project, in: group.sessions).count)]
                + sidebarRows(of: group.project, in: group.sessions)
                    .map { .row($0, project: group.project) }
        }
    }

    /// Whether the sidebar is drawing the folder-first layout: the preference,
    /// and a core new enough to have sent one. A stale core would otherwise
    /// switch the sidebar to an empty list.
    public var folderView: Bool { folderFirst && (!folderRows.isEmpty || !streamAnswered) }

    /// What the folder-first sidebar draws: the core's folder-first layout,
    /// filtered to this window's view.
    public var folderSidebarRows: [Layout.FolderSidebarRow] {
        let rows = Layout.folderRows(folderRows, shown: listedSessions, searching: searching,
                                     collapsedGroups: collapsedGroups,
                                     subheaders: showFolderProjects)
        // Whole-store membership decides "empty", so a folder whose members are
        // merely filtered out of this window is not mistaken for one.
        let used = Set(sessions.map(\.folder))
        return searching || folderRows.isEmpty ? rows
            : Layout.withEmptyFolders(rows, names: folderNames.filter { !used.contains($0) })
    }

    /// Which (folder, project) groups the folder-first sidebar is folding: the
    /// loose block's from the core's own project flag, a subheader's from this
    /// window. Searching ignores both, for the same reason `projectExpanded`
    /// does.
    var collapsedGroups: Set<String> {
        guard !searching else { return [] }
        // Loose-block keys are dropped before the core's are added: that block
        // is a *real* project header folded by `SetProjectCollapsed`, so its
        // state is the core's and only the core's. Without this a stale local
        // key — one written by a client that treated the loose block as a
        // subheader — wins forever, because nothing that writes the core flag
        // can clear it. That is exactly how it presented: the config said not
        // collapsed, the list drew collapsed, and every tap wrote the flag
        // that was already right.
        var groups = folderProjectCollapsed.filter { !$0.hasPrefix("\u{0}") }
        for (name, project) in config?.projects ?? [:] where project.collapsed {
            groups.insert(Layout.groupKey(folder: "", project: name))
        }
        return groups
    }

    /// A project subheader inside a folder folds on its own, and nowhere else:
    /// one project appears under every folder it has members in, and
    /// `SetProjectCollapsed` would fold all of them plus the loose block at
    /// once, which is not what a disclosure triangle means. So this is local —
    /// `UserDefaults`, like `folderFirst`, since it describes a screen only
    /// this app has.
    public func setFolderProject(folder: String, project: String, expanded: Bool) {
        // Never the loose block: that one is `SetProjectCollapsed`'s, and a
        // key written here for it would be unclearable — see `collapsedGroups`.
        guard !folder.isEmpty else { return setProject(project, expanded: expanded) }
        let key = Layout.groupKey(folder: folder, project: project)
        if expanded { folderProjectCollapsed.remove(key) } else { folderProjectCollapsed.insert(key) }
    }

    // Filtered on the way in as well as on the way out: an older build wrote
    // loose-block keys here, and nothing that writes the core's flag can ever
    // clear them. Dropping them at load means the next toggle persists a set
    // that no longer carries them.
    private var folderProjectCollapsed: Set<String> = Set(
        (UserDefaults.standard.stringArray(forKey: AppState.folderProjectCollapsedKey) ?? [])
            .filter { !$0.hasPrefix("\u{0}") }
    ) {
        didSet {
            UserDefaults.standard.set(Array(folderProjectCollapsed),
                                      forKey: Self.folderProjectCollapsedKey)
        }
    }

    static let folderProjectCollapsedKey = "folderProjectCollapsed"

    /// Every session of a project, filtered by nothing — what a reorder has to
    /// renumber, and the fallback layout has to cover.
    private func allSessions(of project: String) -> [Session] {
        sessions.filter { $0.project == project }
    }

    /// Every folder there is, in the core's own order (`sessionview.FolderOrder`:
    /// `order` ascending, 0 last, ties by name), for the "file this session
    /// under…" menu. Global, not per project — a folder spans projects now, so
    /// the menu offers all of them rather than only the ones this project has
    /// members in.
    ///
    /// Unioned with the folder names the sessions themselves claim, because
    /// membership and the folder table are two writes: a session pointing at a
    /// name the table has lost still draws a header (the core builds rows off
    /// the session loop), and a header you can see but cannot file into is
    /// worse than an extra menu item.
    public var folderNames: [String] {
        var folders = config?.folders ?? [:]
        for name in sessions.map(\.folder) where !name.isEmpty && folders[name] == nil {
            folders[name] = FolderMeta()
        }
        return folders.keys.sorted { a, b in
            let x = folders[a]!.order, y = folders[b]!.order
            if x != y { return (x == 0 ? Int64.max : x) < (y == 0 ? Int64.max : y) }
            return a < b
        }
    }

    /// Moves the selection to the next/previous row in sidebar order,
    /// wrapping. The Session menu's replacement for the sidebar `List`'s own
    /// arrow-key navigation, which stops reaching the list the instant a
    /// terminal pane takes first responder — which it does deliberately, so
    /// typing works without clicking first (`PaneTerminalView.viewDidMoveToWindow`).
    public func selectAdjacentSession(by delta: Int) {
        // Rows inside a collapsed section are not on screen; stepping the
        // selection onto one would look like the keystroke did nothing.
        let ids = folderView
            ? folderSidebarRows.compactMap { $0.session?.id }
            : sessionsByProject.flatMap {
                sidebarRows(of: $0.project, in: $0.sessions).compactMap { $0.session?.id }
            }
        guard !ids.isEmpty else { return }
        guard let current = selectedSessionID else {
            selectedSessionID = ids[0]
            return
        }
        if let index = ids.firstIndex(of: current) {
            selectedSessionID = ids[(index + delta + ids.count) % ids.count]
            return
        }
        // The selection is not on screen — its project or folder is collapsed.
        // Step from where its row would be, in the direction asked, rather
        // than jumping to the top whichever way the key points.
        let all = folderView
            ? folderRows.filter { $0.kind == .session }.map(\.id)
            : sessionsByProject.flatMap { group in
                layout(of: group.project, in: allSessions(of: group.project))
                    .filter { !$0.isFolder }.map(\.id)
            }
        guard let at = all.firstIndex(of: current) else {
            selectedSessionID = ids[0]
            return
        }
        let after = Array(all[(at + 1)...]) + Array(all[..<at])
        let order = delta > 0 ? after : after.reversed()
        let visible = Set(ids)
        selectedSessionID = order.first(where: visible.contains) ?? ids[0]
    }

    /// Manual reordering is meaningless while the core sorts by last-opened —
    /// the next open would undo it. The TUI disables shift+↑↓ for the same
    /// reason rather than letting a move silently do nothing.
    ///
    /// Off in the folder-first lens too, and not because a move there is hard:
    /// `move(_:by:)` reorders against the *project-first* layout, which that
    /// list is not showing. A session whose next row on screen belongs to
    /// another project has nothing to swap with and the move silently does
    /// nothing; a loose one swaps with a whole folder block and persists an
    /// order the list it came from cannot show — the invisible-write half of
    /// the bug CLAUDE.md records for shift+↑↓. A disabled item says so; a
    /// no-op does not. The upgrade, if it is ever wanted, is for
    /// `ReorderSessions` to take the (folder, project) bucket's order the way
    /// it already takes the project's.
    public var canReorder: Bool { config?.sortRecentFirst != true && !folderView }

    // MARK: Agent table
    //
    // Every list here is the core's (`AgentOptions`, then each snapshot's
    // `agents`), filtered by the config's `excluded_models` the way
    // `internal/tui`'s `shownModels` does. No list is spelled out on this side,
    // and an agent the table does not mention gets none: no fallback to
    // another agent's.

    public var allAgentNames: [String] {
        // A core that answered with nothing at all would otherwise leave every
        // picker empty and unselectable; claude is what the TUI falls back to.
        agentOptions.isEmpty ? ["claude"] : agentOptions.map(\.name)
    }

    public var agentNames: [String] {
        let names = allAgentNames
        let hidden = hiddenAgents
        let visible = names.filter { !hidden.contains($0) }
        // Match the TUI if a hand-edited config hides every agent.
        return visible.isEmpty ? Array(names.prefix(1)) : visible
    }

    public var hiddenAgents: Set<String> { Set(config?.excludedAgents ?? []) }

    public func setAgentExcluded(_ agent: String, hidden: Bool) {
        mutate("Save setting", showsProgress: false) {
            try $0.setAgentExcluded(agent: agent, on: hidden)
            return nil
        }
    }

    private func option(_ agent: String) -> AgentOption? {
        agentOptions.first { $0.name == agent }
    }

    /// The model IDs `agent`'s picker offers: the core's full list minus the
    /// hidden ones, "default" always kept. OpenCode's list belongs to the
    /// project; until discovery succeeds it offers only "default".
    public func models(for agent: String, project: String = "") -> [String] {
        let hidden = Set(config?.excludedModels[agent] ?? [])
        return allModels(for: agent, project: project).filter {
            $0 == NewSessionForm.defaultChoice || !hidden.contains($0)
        }
    }

    private func allModels(for agent: String, project: String) -> [String] {
        if agent == NewSessionForm.openCode {
            let models = openCodeOptions(for: project)?.models ?? []
            return [NewSessionForm.defaultChoice] + models.sorted(by: Self.openCodeModelOrder)
        }
        return option(agent)?.models ?? []
    }

    private static func openCodeModelOrder(_ lhs: String, _ rhs: String) -> Bool {
        // Numeric comparison puts version 6.10 before 6.2 in descending order.
        lhs.compare(rhs, options: .numeric) == .orderedDescending
    }

    /// What a picker shows for `id`: the core's display name, else the ID.
    public func modelLabel(_ id: String, agent: String) -> String {
        option(agent)?.modelNames[id] ?? id
    }

    /// The thinking-level choices for `model` on `agent`: the model's own list
    /// when the core serves one, else the agent's (which is model "default"'s).
    public func thinking(for agent: String, model: String) -> [String] {
        guard let o = option(agent) else { return [] }
        return o.modelThinking[model] ?? o.thinking
    }

    /// Whether `agent`'s model control is a picker or a free-text field —
    /// `agentUsesFreeTextModel`, keyed off the served list being empty.
    public func hasModelList(for agent: String) -> Bool {
        agent == NewSessionForm.openCode || !(option(agent)?.models.isEmpty ?? true)
    }

    /// The thinking choices a form offers: OpenCode's are the effective
    /// model's own variants, everything else's the core's table.
    public func thinking(for form: NewSessionForm, model: String) -> [String] {
        guard form.isOpenCode else { return thinking(for: form.agent, model: model) }
        guard let o = openCodeOptions(for: form.project) else { return [NewSessionForm.defaultChoice] }
        return o.efforts(model: model, agent: form.openCodeAgent)
    }

    // MARK: OpenCode choices

    public enum OpenCodeLoad: Equatable, Sendable {
        case loading
        case loaded(OpenCodeOptions)
        /// Why not, in words for the sheet. The form still works: OpenCode
        /// picks its own agent and model.
        case unavailable(String)
    }

    /// Per project, from `OpenCodeOptions`. Not polled: the sheet asks when
    /// OpenCode is the agent and the project changes.
    public private(set) var openCodeLoads: [String: OpenCodeLoad] = [:]

    public func openCodeOptions(for project: String) -> OpenCodeOptions? {
        if case .loaded(let o) = openCodeLoads[project] { return o }
        return nil
    }

    /// Fetches `project`'s choices. A failure leaves a previous good answer
    /// in place — a flaky call must not empty the pickers under a user — and
    /// otherwise says why, an older core's "unknown method" in plain words.
    public func loadOpenCodeOptions(project: String) async {
        guard !project.isEmpty else { return }
        if openCodeOptions(for: project) == nil { openCodeLoads[project] = .loading }
        do {
            let o = try await withoutBlockingTheUI { [client] in try client.openCodeOptions(project: project) }
            openCodeLoads[project] = .loaded(o)
        } catch {
            guard openCodeOptions(for: project) == nil else { return }
            let message = error.localizedDescription
            openCodeLoads[project] = .unavailable(
                message.hasPrefix("unknown method") ? "This core is too old to list OpenCode's choices." : message)
        }
    }

    /// One row of Settings' Hidden models list.
    public struct ModelRow: Identifiable, Hashable, Sendable {
        public var id: String
        public var label: String
        public var hidden: Bool
    }

    /// Every named model for this agent, including the ones hidden in pickers.
    public func modelRows(for agent: String) -> [ModelRow] {
        let hidden = Set(config?.excludedModels[agent] ?? [])
        return (option(agent)?.models ?? []).filter { $0 != NewSessionForm.defaultChoice }.map {
            ModelRow(id: $0, label: modelLabel($0, agent: agent), hidden: hidden.contains($0))
        }
    }

    public func openCodeModelCatalog() async throws -> OpenCodeModelCatalog {
        try await withoutBlockingTheUI { [client] in try client.openCodeModelCatalog() }
    }

    /// Saved exclusions remain editable even when discovery can't find them.
    public func openCodeModelRows(discovered: [String]) -> [ModelRow] {
        let agent = NewSessionForm.openCode
        let hidden = hiddenOpenCodeIDs
        return hidden.union(discovered).subtracting([NewSessionForm.defaultChoice])
            .sorted(by: Self.openCodeModelOrder).map {
                ModelRow(id: $0, label: modelLabel($0, agent: agent), hidden: hidden.contains($0))
            }
    }

    private var hiddenOpenCodeIDs: Set<String> {
        Set(config?.excludedModels[NewSessionForm.openCode] ?? []).subtracting([NewSessionForm.defaultChoice])
    }

    public var hiddenModelCount: Int {
        hiddenOpenCodeIDs.count
            + allAgentNames.filter { $0 != NewSessionForm.openCode }
                .flatMap { modelRows(for: $0) }.filter(\.hidden).count
    }

    public func setModelExcluded(agent: String, model: String, hidden: Bool) {
        // The toggle and any save error are shown in Settings. A transient
        // progress item in the main toolbar makes the adjacent usage badge blink.
        mutate("Save setting", showsProgress: false) {
            try $0.setModelExcluded(agent: agent, model: model, on: hidden)
            return nil
        }
    }

    // MARK: New-session form

    /// A form seeded the way both front ends open it: `project`, the stored
    /// auto-submit default, and the last agent used.
    public func newSessionForm(project: String) -> NewSessionForm {
        var form = NewSessionForm()
        form.project = project
        form.autoSubmit = config?.autoSubmitDefault ?? false
        presetAgent(in: &form)
        applyProject(to: &form)
        return form
    }

    /// What a New Session sheet opens with: a refused create's form and the
    /// core's words for why, if one is waiting — else a fresh form carrying
    /// the saved prompt draft.
    public func openNewSessionForm(project: String) -> (NewSessionForm, error: String?) {
        if let failed = failedCreate {
            failedCreate = nil
            var form = failed.form
            if !agentNames.contains(form.agent) { presetAgent(in: &form) }
            return (form, failed.error)
        }
        var form = newSessionForm(project: project)
        form.prompt = promptDraft
        return (form, nil)
    }

    public struct FailedCreate: Equatable, Sendable {
        public var form: NewSessionForm
        public var error: String
    }

    /// The first prompt as last typed, kept until a create with it succeeds —
    /// across Cancel, a refused create and a quit, the way `internal/tui`'s
    /// `draft.go` keeps it beside client.toml. `UserDefaults` rather than a
    /// file: it is this front end's own state, like `diffTool`. Both sheets
    /// write it on every edit, which is what covers a quit or a crash too.
    public var promptDraft: String {
        get { defaults.string(forKey: Self.promptDraftKey) ?? "" }
        set {
            if newValue.trimmed.isEmpty { defaults.removeObject(forKey: Self.promptDraftKey) }
            else { defaults.set(newValue, forKey: Self.promptDraftKey) }
        }
    }

    static let promptDraftKey = "newSessionPromptDraft"

    /// The project changed: its base branch replaces the form's. The agent is
    /// global, so a project switch leaves it alone.
    public func applyProject(to form: inout NewSessionForm) {
        form.seedBaseBranch(config?.projects[form.project])
        clampChoices(of: &form)
    }

    /// What a create sends for `form`'s model, thinking and OpenCode agent.
    func sendFields(_ form: NewSessionForm) -> (model: String, thinking: String, openCodeAgent: String) {
        form.sendFields(opencode: openCodeOptions(for: form.project))
    }

    /// Presets the agent from `last_agent` — at open, and again when the agent
    /// names or `last_agent` arrive under an open form (see `presetAgent`).
    /// An unchanged agent keeps its model by value, as a table change does.
    public func presetAgent(in form: inout NewSessionForm) {
        let before = form.agent
        form.presetAgent(config?.lastAgentName, agentNames: agentNames)
        if form.agent == before { keepChoices(of: &form) } else { clampChoices(of: &form) }
    }

    /// The agent or the model changed: keep model and thinking on values that
    /// are still offered, by value.
    public func clampChoices(of form: inout NewSessionForm) {
        form.clampOpenCodeAgent(openCodeOptions(for: form.project))
        let f = form
        form.clampChoices(models: models(for: f.agent, project: f.project), thinking: { self.thinking(for: f, model: $0) })
    }

    /// The table or the hidden list changed under an open form: the same, but
    /// a chosen model that left the list stays chosen as the extra entry.
    public func keepChoices(of form: inout NewSessionForm) {
        form.clampOpenCodeAgent(openCodeOptions(for: form.project))
        let f = form
        form.clampChoices(models: models(for: f.agent, project: f.project), thinking: { self.thinking(for: f, model: $0) },
                          keep: true)
    }

    /// The palette to draw with: the config's theme, resolved against the
    /// served list. `config.ThemeByName`'s fallbacks, plus the ANSI one.
    public var palette: ThemePalette? {
        ThemePalette.resolved(config?.theme ?? "", in: themes)
    }

    /// What the theme picker offers, plus whatever is stored if the core has
    /// not heard of it — an older core against a newer config.toml, which is
    /// rarer than it was when this list was hardcoded but still possible.
    ///
    /// Never empty: a core too old to answer `Themes` would otherwise leave
    /// the picker with no rows at all, which is the same "renders blank and
    /// writes nothing" trap as an unmatched tag — and permanent, since
    /// `loadThemes` would retry that core forever.
    public var themeNames: [String] {
        let known = themes.isEmpty ? ["default"] : themes.map(\.name)
        guard let stored = config?.theme, !stored.isEmpty, !known.contains(stored) else { return known }
        return known + [stored]
    }

    // MARK: Lifecycle

    private func updateLoop() async {
        #if os(macOS)
        while !Task.isCancelled {
            let found = await UpdateCheck.newerVersion(than: WhatsNew.version)
            if found != appUpdate { appUpdate = found }
            try? await Task.sleep(for: .seconds(6 * 3600))
        }
        #endif
    }

    public func start() {
        guard tasks.isEmpty else { return }
        stopped = false
        // Here rather than in `init`: `--selftest` exits inside `bootstrap()`
        // from an unbundled binary, where reaching the notification center at
        // all would trap.
        notifier = Notifier(app: self)
        tasks = [
            // The cold-start pull: the stream is the render path, but the
            // first snapshot is a beat away and a core too old to stream at
            // all would otherwise show an empty sidebar forever.
            Task { [weak self] in await self?.refresh() },
            Task { [weak self] in await self?.pollLoop() },
            Task { [weak self] in await self?.loadAgentOptions() },
            Task { [weak self] in await self?.loadThemes() },
            Task { [weak self] in await self?.loadGhosttyConfig() },
            Task { [weak self] in await self?.updateLoop() },
        ]
        watch = Task { [weak self] in await self?.watchLoop() }
    }

    /// Kept apart from `tasks` so `resume` can replace it alone.
    @ObservationIgnored private var watch: Task<Void, Never>?

    /// The phone is back from the background: reconnect now rather than trust
    /// the stream it left with.
    ///
    /// iOS suspends the app and often reclaims its sockets while it is away,
    /// but a half-open TCP stream says nothing until keepalive gives up
    /// (~30s, `StreamSocket.enableKeepalive`) — and all that time the list
    /// kept the last snapshot and the badge said connected, a stale list that
    /// looked current. So the watch loop is restarted on a fresh connection,
    /// which answers with a whole snapshot at once, and the config is pulled
    /// so `connection` says straight away if the core is gone. A stream that
    /// was still healthy costs one reconnect; nothing on screen flickers,
    /// since the list is replaced only when the new snapshot lands.
    public func resume() {
        guard !tasks.isEmpty else { return }  // disconnected: nothing to resume
        watch?.cancel()
        streaming = false
        watch = Task { [weak self] in await self?.watchLoop() }
        Task { [weak self] in await self?.refreshConfig() }
    }

    /// Retries until it lands: the app can start before `moomux serve` does,
    /// and without the table the new-session form has no pickers at all. Only
    /// a seed: each snapshot's `agents` replaces it, since the core rebuilds
    /// the model lists as agent-usage rewrites them. It stays for a core too
    /// old to put the table on the stream.
    private func loadAgentOptions() async {
        while !Task.isCancelled, agentOptions.isEmpty {
            if let options = try? await withoutBlockingTheUI({ [client] in
                try client.agentOptions()
            }), !options.isEmpty {
                // A snapshot may have landed during the call, and is newer.
                if agentOptions.isEmpty { agentOptions = options }
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// Same retry-until-answered loop as `loadAgentOptions`, and for the same
    /// reason: a static table in the core's binary, and without it every state
    /// icon renders in the fallback colors.
    private func loadThemes() async {
        while !Task.isCancelled, themes.isEmpty {
            if let served = try? await withoutBlockingTheUI({ [client] in
                try client.themes()
            }), !served.isEmpty {
                themes = served
                return
            }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    public func stop() {
        stopped = true
        tasks.forEach { $0.cancel() }
        tasks = []
        watch?.cancel()
        watch = nil
        #if !os(macOS)
        // The badge stays: on the phone this is a switch to another computer,
        // and background refresh still counts this one. Forgetting it is what
        // zeroes its share.
        badgeCount = -1
        #endif
    }

    /// Config has no push channel; everything else arrives on the stream.
    /// One small round trip every two seconds, which is what keeps project
    /// order, emoji and the shared settings fresh with no invalidation logic.
    private func pollLoop() async {
        while !Task.isCancelled {
            await refreshConfig()
            // Only while nothing is streaming. A core too old to serve `Watch`
            // (or one whose stream just dropped) would otherwise show the list
            // as it stood at startup, forever, while `connection` said
            // "connected" — sessions created or deleted elsewhere never
            // arriving is not something the user can see is happening.
            if !streaming { await refreshSessions() }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    /// ⌘R, and every mutation once it lands: the config now, and a *snapshot*
    /// now rather than at the core's next tick.
    ///
    /// It deliberately does not pull `Sessions` while the stream is healthy.
    /// The pulled list is ordered by `App.Sessions()` alone — the "sessions
    /// with a live tmux window float to the top" tiebreak is applied by
    /// `internal/sessionview`, on the stream — so adopting one would re-sort
    /// the sidebar and let the next snapshot sort it back a beat later. A
    /// nudge answers with the same list the stream would have sent, in the
    /// order it would have sent it.
    /// An explicit refresh: the expensive per-session state is otherwise only
    /// fetched on demand, so this is the one place it is re-fetched rather than
    /// served from cache.
    public func refreshNow() async {
        await refresh()
        if let id = selectedSessionID { await loadStatus(for: id, force: true) }
    }

    public func refresh() async {
        await refreshConfig()
        if streaming {
            client.nudge()
        } else {
            await refreshSessions()
        }
    }

    private func refreshConfig() async {
        do {
            let answer = try await withoutBlockingTheUI { [client] in try client.config() }
            // A needless write every 2s rebuilds an open project picker.
            if answer.config != config { config = answer.config }
            if answer.projectEmoji != projectEmoji { projectEmoji = answer.projectEmoji }
            if connection != .connected { connection = .connected }
        } catch {
            // Deliberately leaves the last-good config in place; a failed call
            // must never read as "every project was removed".
            let down = Connection.down(error.localizedDescription)
            if connection != down { connection = down }
        }
    }

    private func refreshSessions() async {
        // Not after `stop()`: on the phone a forgotten computer's late answer
        // would put its share back on the badge.
        guard let fresh = try? await withoutBlockingTheUI({ [client] in try client.sessions() }),
              !Task.isCancelled
        else { return }  // `connection` already carries the failure
        // The stream may have started while this was in flight: its snapshot
        // is newer, and this list is in the pull's order.
        guard !streaming else { return }
        // A pulled list has no layout. Rows from the last snapshot would
        // leave every session since then out of the sidebar.
        if !rows.isEmpty { rows = [:] }
        if !folderRows.isEmpty { folderRows = [] }
        adopt(sessions: fresh)
    }

    func setStatus(_ status: MoomuxClient.SessionStatus, for id: Session.ID) {
        if statuses[id] != status { statuses[id] = status }
        statusFetchedAt[id] = Date()
        statusFailed.remove(id)
    }

    /// Loads (or reloads) worktree state and change counts for one session.
    public func loadStatus(for id: Session.ID, force: Bool = false,
                           maxAge: TimeInterval? = nil) async {
        let stale = statusFetchedAt[id].map { Date().timeIntervalSince($0) >= (maxAge ?? Self.statusTTL) } ?? true
        guard force || statuses[id] == nil || stale else { return }
        // Snapshots land several a second; one fetch at a time per session.
        guard statusInFlight.insert(id).inserted else { return }
        defer { statusInFlight.remove(id) }
        do {
            let status = try await withoutBlockingTheUI { [client] in
                try client.status(id: id)
            }
            setStatus(status, for: id)
        } catch {
            // Leave whatever was there; `connection` already carries the
            // failure, and a missing status row is not worth a second alarm.
            // Only the delete dialog needs to know the check did not happen.
            statusFailed.insert(id)
        }
    }

    /// Takes a new session list, from either channel, and prunes everything
    /// keyed by an id that is no longer in it — a session can disappear
    /// without going through this app (the TUI, the CLI, another front end),
    /// and a pooled tmux client left behind would leak forever.
    private func adopt(sessions fresh: [Session]) {
        guard !stopped else { return }
        // `@Observable` fires on any assignment, equal or not, and this lands
        // on every raw watcher event — several a second while an agent is
        // writing its log — so an unguarded write re-renders every row that
        // often for a list that rarely changes.
        if fresh != sessions { sessions = fresh }
        let live = Set(fresh.map(\.id))
        let pruned = statuses.filter { live.contains($0.key) }
        if pruned.count != statuses.count {
            statuses = pruned
            statusFetchedAt = statusFetchedAt.filter { live.contains($0.key) }
        }
        for id in attachedSessions where !live.contains(id) { detach(id: id) }
        if !deleting.isEmpty { deleting.formIntersection(live) }
        reviving.formIntersection(live)
        updateDockBadge()  // needsInputCount filters visibleSessions
    }

    /// Detaches panes whose tmux went away. Snapshot path only: a pulled list
    /// carries no views, so the views it would be judged by are the last
    /// snapshot's.
    func detachParked() {
        reviving = reviving.filter { views[$0]?.state == .parked }
        // tmux went away under an attached pane — `/kill`, `moomux park`, a
        // kill from the TUI. libghostty does **not** close the surface when
        // its child exits: measured, with `waitAfterCommand: false` on the
        // surface *and* in the pane config, this build reports the exit as
        // `GHOSTTY_ACTION_SHOW_CHILD_EXITED`, which libghostty-spm does not
        // handle, so ghostty writes "Process exited. Press any key to close
        // the terminal." into the grid and keeps the surface — no
        // `close_surface_cb`, so no `terminalDidClose`. The snapshot already
        // knows tmux is gone; detach off that rather than off a callback that
        // never comes. `.parked` exactly and never `!isAlive`: unknown means
        // "no snapshot yet", which must not tear a live pane down.
        for id in attachedSessions where views[id]?.state == .parked && !reviving.contains(id) {
            detach(id: id)
        }
    }

    /// The render path: sessions in display order and a view per session, one
    /// snapshot per tick, reconnecting until stopped. Mirrors `ipc.Client.Run`,
    /// backoff included.
    ///
    /// A snapshot is absolute state, so the whole view map is replaced rather
    /// than merged. (It used to be merged, because `watcher.MultiWatcher` fans
    /// out one path-keyed snapshot per agent and each carried only its own
    /// agent's sessions. `internal/sessionview` does that join now, along with
    /// the tmux-liveness one that decided "parked".)
    private func watchLoop() async {
        var backoff = Duration.milliseconds(200)
        // A watcher tick that races an agent's half-written status file
        // reports Err for that one tick and clears on the next (see the Go
        // watcher's parseFile) — surfacing it immediately just flashes the
        // banner in step with normal agent activity. Requiring it twice in a
        // row tells a real problem (unreadable dir, persistent parse
        // failure) from that self-clearing race.
        var pendingWatcherError: String?
        while !Task.isCancelled {
            do {
                for try await snapshot in client.watch() {
                    if !streamAnswered { streamAnswered = true }
                    backoff = .milliseconds(200) // a working connection earns a fast retry
                    // A core older than the derived-state protocol streams the
                    // previous shape, which decodes into an *empty* snapshot
                    // rather than failing. Adopting it blanks a sidebar the
                    // pull just filled, and the reconnect flickers it back —
                    // so hand the list back to the poll loop and say why.
                    guard snapshot.derived else {
                        streaming = false
                        set(statusError: "this moomux core is too old for this app"
                            + " — update it, or the session list is all you get")
                        continue
                    }
                    streaming = true
                    apply(snapshot)
                    if let err = snapshot.err, err == pendingWatcherError {
                        set(statusError: err)
                    } else {
                        set(statusError: nil)
                    }
                    pendingWatcherError = snapshot.err
                }
                throw MoomuxClient.Failure.disconnected
            } catch {
                // First: a loop cancelled by `resume` must not write state
                // under the loop that replaced it — `streaming = false` landing
                // after the new stream set it would send the poll loop back to
                // pulling a list the stream is already serving.
                guard !Task.isCancelled else { return }
                streaming = false
                if !streamAnswered { streamAnswered = true }
                pendingWatcherError = nil
                set(statusError: "status stream lost (\(error.localizedDescription)); reconnecting")
            }
            try? await Task.sleep(for: backoff)
            backoff = min(backoff * 2, .seconds(5))
        }
    }

    /// One snapshot onto the store, notifications and badge included. The
    /// watch loop's body, shared with `pollOnce` so a background refresh
    /// cannot notify by different rules than the foreground stream.
    private func apply(_ snapshot: Snapshot) {
        if snapshot.views != views {
            let previous = views
            views = snapshot.views
            let now = Date()
            stateSince = views.reduce(into: [:]) { out, kv in
                let old = stateSince[kv.key]
                out[kv.key] = old?.state == kv.value.state ? old : (kv.value.state, now)
            }
            notifier?.report(previous: previous, current: views)
        }
        if snapshot.rows != rows { rows = snapshot.rows }
        if snapshot.folderRows != folderRows { folderRows = snapshot.folderRows }
        let drawable = snapshot.usage.flatMap { $0.isDrawable ? $0 : nil }
        if drawable != usage { usage = drawable }
        let codexDrawable = snapshot.codexUsage.flatMap { $0.isDrawable ? $0 : nil }
        if codexDrawable != codexUsage { codexUsage = codexDrawable }
        if snapshot.usageSetup != usageSetup { usageSetup = snapshot.usageSetup }
        if snapshot.updateAvailable != coreUpdate { coreUpdate = snapshot.updateAvailable }
        if snapshot.whatsNew != coreWhatsNew { coreWhatsNew = snapshot.whatsNew }
        if let agents = snapshot.agents, agents != agentOptions { agentOptions = agents }
        adopt(sessions: snapshot.sessions)
        detachParked()
        // The detail pane's counts and the row badge for what is on screen:
        // loadStatus is a no-op until the entry is `selectedStatusRefresh` old.
        if let id = selectedSessionID, views[id]?.gitOK == true {
            Task { await loadStatus(for: id, maxAge: Self.selectedStatusRefresh) }
        }
    }

    /// One snapshot, then hang up: the phone's background refresh.
    ///
    /// iOS gives a suspended app a few seconds now and then and never holds
    /// the `Watch` stream for it, so this opens the stream, applies the first
    /// snapshot exactly as the loop would, and closes it. Against the views
    /// the store already had, that posts a banner for every session that
    /// started waiting while the phone was in a pocket and moves the badge.
    /// A store with no views yet — iOS relaunched the app cold in the
    /// background — only seeds and sets the badge, the same launch guard
    /// `Notifier.transitions` applies in the foreground.
    public func pollOnce() async throws {
        if notifier == nil { notifier = Notifier(app: self) }
        for try await snapshot in client.watch() {
            guard snapshot.derived else { return }
            apply(snapshot)
            return
        }
    }

    /// `@Observable` fires on any assignment, equal or not, so an unchanged
    /// error re-renders every list row once per watcher tick.
    private func set(statusError message: String?) {
        if statusError != message { statusError = message }
    }

    #if !os(macOS)
    /// The last count handed to the icon badge, so an unchanged one costs
    /// nothing. macOS has no equivalent: `badgeLabel` is a plain property.
    private var badgeCount = -1
    #endif

    /// The quiet half of the notification surface: no sound, no banner, just a
    /// count that is there when you look. It is **not** free of authorization —
    /// macOS drops `badgeLabel` on the floor unless the app has the badge
    /// permission, which is why `Notifier` asks for `.badge` alongside `.alert`.
    /// `nil` rather than "0" — a zero badge is still a badge.
    private func updateDockBadge() {
        let count = needsInputCount
        #if os(macOS)
        // `NSApp?`: there is no application object under `--selftest`, and
        // `demo()` drives the snapshot path that lands here.
        NSApp?.dockTile.badgeLabel = count == 0 ? nil : "\(count)"
        #else
        // No dock tile on iOS; the same count goes to the app icon badge —
        // but only when it moves. `updateDockBadge` runs from `adopt`, i.e.
        // several times a second while an agent writes its log, and
        // `setBadgeCount` is an XPC round trip each time. Same guard, and the
        // same reason, as `set(statusError:)` above.
        if badgeCount != count {
            badgeCount = count
            notifier?.setBadge(count)
        }
        #endif
    }

    public nonisolated static func demo() {
        assert(fontFamilies(["Menlo"], selected: "") == ["Menlo"], "the system font is not a family")
        assert(fontFamilies(["Menlo"], selected: "Menlo") == ["Menlo"], "installed once, listed once")
        assert(fontFamilies(["Menlo"], selected: "Gone") == ["Gone", "Menlo"],
               "an uninstalled stored family stays selectable, or the Picker renders blank")

        // The diff tool command is argv, never a shell line: a program name and
        // its flags, with the worktree appended by the caller.
        assert(diffToolArguments("  ") == [])
        assert(diffToolArguments("diffier") == ["diffier"])
        assert(diffToolArguments(" code  --diff ") == ["code", "--diff"])

        // Search matches `internal/tui/search.go`: name, case-insensitively,
        // substring — and an all-whitespace query is not a search, or typing a
        // space would empty the sidebar.
        // `Session` decodes and is never constructed, so a fixture is JSON.
        func sample(_ name: String) -> Session {
            try! Wire.decoder.decode(Session.self, from: Data(
                #"{"id":"p:\#(name)","project":"p","name":"\#(name)","branch":"feature/x"}"#.utf8))
        }
        // `SessionView` decodes and is never constructed either.
        func view(_ id: String, state: String, quip: String = "", prompt: String = "",
                  label: String = "", gitOK: Bool = false, dirty: Bool = false,
                  unpushed: Bool = false) -> SessionView {
            try! Wire.decoder.decode(SessionView.self, from: Data(#"""
            {"id":"\#(id)","state":"\#(state)","quip":"\#(quip)","prompt":"\#(prompt)",
             "label":"\#(label)","git_ok":\#(gitOK),"dirty":\#(dirty),"unpushed":\#(unpushed)}
            """#.utf8))
        }
        let rows = [sample("Alpha"), sample("beta"), sample("gamma-ALPHA")]
        assert(matchSessions(rows, query: "").count == 3)
        assert(matchSessions(rows, query: "   ").count == 3, "whitespace is not a query")
        assert(matchSessions(rows, query: "alpha").map(\.name) == ["Alpha", "gamma-ALPHA"])
        assert(matchSessions(rows, query: "  ALPHA ").count == 2, "trimmed and case-folded")
        assert(matchSessions(rows, query: "zzz").isEmpty)
        // The branch is not searched, though it is the most tempting extra.
        assert(matchSessions(rows, query: "feature").isEmpty)

        // The core serves the effective state, and "parked" already means
        // "its tmux session is gone" — there is no second poll to join against
        // here any more, so `isAlive` is a reading of that one field.
        MainActor.assumeIsolated {
            let app = AppState()
            app.streamAnswered = true  // not the saved Group-by-Folder preference
            let s = sample("Alpha")
            assert(app.state(for: s) == .unknown, "no snapshot yet is unknown, not parked")
            assert(!app.isAlive(s), "and nothing is attachable until one arrives")
            assert(app.label(for: s) == "unknown", "with nothing served, the local name")
            app.views = [s.id: view(s.id, state: "working", quip: "moo-mentum building",
                                    label: "grazing")]
            assert(app.state(for: s) == .working)
            assert(app.isAlive(s))
            assert(app.quip(for: s) == "moo-mentum building")
            // The served wording wins, so both front ends say the same thing
            // about the same session.
            assert(app.label(for: s) == "grazing")
            app.views = [s.id: view(s.id, state: "parked")]
            assert(app.state(for: s) == .parked)
            assert(!app.isAlive(s), "parked is exactly \"tmux is gone\"")

            // The prompt the core recovered wins over the stored one, and the
            // stored one is all there is before the first snapshot.
            app.views = [s.id: view(s.id, state: "working", prompt: "recovered")]
            assert(app.prompt(for: s) == "recovered")
            app.views = [s.id: view(s.id, state: "working")]
            assert(app.prompt(for: s).isEmpty)

            // A pane whose tmux was killed under it has to be let go of: the
            // surface never tells us, so the snapshot is the only signal.
            app.attach(s)
            assert(app.attachedSessions.contains(s.id), "live: attach is immediate")
            app.adopt(sessions: [s])
            assert(app.attachedSessions.contains(s.id), "still live, still attached")
            app.views = [s.id: view(s.id, state: "parked")]
            app.adopt(sessions: [s])
            app.detachParked()
            assert(!app.attachedSessions.contains(s.id), "tmux gone: pane goes with it")
            // …but not one just revived: the snapshot after a revive can still
            // say parked, and tearing the pane down off it is what C2 was.
            app.views = [s.id: view(s.id, state: "working")]
            app.attach(s)
            app.views = [s.id: view(s.id, state: "parked")]
            app.reviving.insert(s.id)
            app.adopt(sessions: [s])
            app.detachParked()
            assert(app.attachedSessions.contains(s.id), "reviving: a stale parked view keeps the pane")
            app.views = [s.id: view(s.id, state: "working")]
            app.detachParked()
            app.views = [s.id: view(s.id, state: "parked")]
            app.detachParked()
            assert(!app.attachedSessions.contains(s.id), "once live, parked means gone")
            // Unknown is "no snapshot yet", not "tmux is gone", so a
            // snapshot that has lost the view must leave the pane alone.
            app.views = [s.id: view(s.id, state: "working")]
            app.attach(s)
            app.views = [:]
            app.adopt(sessions: [s])
            app.detachParked()
            assert(app.attachedSessions.contains(s.id), "unknown is not parked")
        }

        // The agent table's fallbacks, which decide what every picker in the
        // new-session form contains. Same rules as `internal/tui`'s
        // agentNames / modelNamesFor / thinkingNamesFor.
        MainActor.assumeIsolated {
            let suite = "app.moomux.agent-choices-test.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite)!
            defer { defaults.removePersistentDomain(forName: suite) }
            let app = AppState(defaults: defaults)
            app.streamAnswered = true  // not the saved Group-by-Folder preference
            // A core that never answered must still leave the form usable.
            assert(app.agentNames == ["claude"], "\(app.agentNames)")
            assert(app.models(for: "claude").isEmpty)

            app.agentOptions = [
                AgentOption(name: "claude", models: ["default", "opus"],
                            thinking: ["default", "ultrathink"]),
                AgentOption(name: "codex", models: ["default", "gpt"], thinking: ["default", "high"]),
                AgentOption(name: "opencode", thinking: ["default", "think"]),
            ]
            assert(app.agentNames == ["claude", "codex", "opencode"])
            assert(app.models(for: "codex") == ["default", "gpt"])
            // opencode's list is the project's, discovered: "default" alone
            // until it arrives. Nothing falls back to another agent's.
            assert(app.models(for: "opencode", project: "p") == ["default"] && app.hasModelList(for: "opencode"))
            app.openCodeLoads["p"] = .loaded(OpenCodeOptions(
                models: ["a/fast", "a/deep"], defaultModel: "a/fast", variants: ["a/deep": ["low", "high"]],
                agents: [OpenCodeAgent(id: "build"), OpenCodeAgent(id: "plan", model: "a/deep")]))
            assert(app.models(for: "opencode", project: "p") == ["default", "a/fast", "a/deep"])
            assert(app.models(for: "opencode", project: "q") == ["default"], "another project's list is not p's")
            app.openCodeLoads["q"] = .loaded(OpenCodeOptions(models: ["a/gpt-6.2", "a/gpt-6.10", "a/gpt-5.6"]))
            let descendingModels = ["a/gpt-6.10", "a/gpt-6.2", "a/gpt-5.6"]
            assert(app.models(for: "opencode", project: "q") == ["default"] + descendingModels)
            app.config = try! Wire.decoder.decode(Config.self, from: Data(
                #"{"excluded_models":{"opencode":["a/fast","a/retired"]}}"#.utf8))
            assert(app.models(for: "opencode", project: "p") == ["default", "a/deep"])
            let catalogRows = app.openCodeModelRows(discovered: ["a/fast", "a/deep"] + descendingModels)
            assert(catalogRows.map(\.id) == ["a/retired"] + descendingModels + ["a/fast", "a/deep"])
            assert(catalogRows.filter(\.hidden).map(\.id) == ["a/retired", "a/fast"] && app.hiddenModelCount == 2)
            assert(app.openCodeModelRows(discovered: []).map(\.id) == ["a/retired", "a/fast"],
                   "saved exclusions are editable even without discovery")
            app.config = nil
            var oc = NewSessionForm()
            oc.project = "p"
            oc.agent = "opencode"
            app.clampChoices(of: &oc)
            assert(oc.openCodeAgent == "build", "the project's default agent")
            oc.openCodeAgent = "plan"
            oc.thinking = "high"
            app.clampChoices(of: &oc)
            assert(oc.thinking == "high", "plan's own model has the effort")
            assert(app.sendFields(oc).model == "a/deep#high" && app.sendFields(oc).openCodeAgent == "plan")
            oc.model = "a/fast"
            app.clampChoices(of: &oc)
            assert(oc.thinking == "default", "a/fast has no variants: the effort resets with the model")
            oc.model = "a/deep"
            oc.project = "q"
            app.applyProject(to: &oc)
            assert(oc.model == "default", "a project switch drops a model it does not offer")
            app.openCodeLoads = [:]
            assert(app.models(for: "nonesuch").isEmpty, "no fallback list")
            assert(app.thinking(for: "codex", model: "gpt") == ["default", "high"])
            assert(app.thinking(for: "nonesuch", model: "default").isEmpty, "no fallback list")

            // New Session opens on the last agent used, whatever the project,
            // and a project switch leaves it alone.
            app.config = try! Wire.decoder.decode(Config.self, from: Data(#"""
            {"last_agent":"codex","projects":{"p":{"repo":"/p","agent":"opencode"}}}
            """#.utf8))
            var preset = app.newSessionForm(project: "p")
            assert(preset.agent == "codex", "last_agent, not the project's stale agent")
            assert(preset.model == "default" && preset.thinking == "default")
            app.config?.excludedAgents = ["codex"]
            assert(app.agentNames == ["claude", "opencode"] && app.allAgentNames.contains("codex"))
            assert(app.newSessionForm(project: "p").agent == "claude", "skip the hidden last agent")
            app.config?.excludedAgents = ["claude", "codex", "opencode"]
            assert(app.agentNames == ["claude"] && app.newSessionForm(project: "p").canCreate,
                   "a hand-edited config must still leave New Session usable")
            var failed = preset
            failed.existingBranch = "work"
            failed.ticket = "T-123"
            failed.prompt = "Continue the work"
            app.failedCreate = FailedCreate(form: failed, error: "Create refused")
            let retry = app.openNewSessionForm(project: "p")
            assert(retry.0.agent == "claude" && retry.0.prompt == failed.prompt && retry.0.ticket == failed.ticket)
            assert(retry.error == "Create refused" && app.failedCreate == nil)
            app.config?.excludedAgents = []
            preset.project = ""
            app.applyProject(to: &preset)
            assert(preset.agent == "codex")
            assert(app.dangerousToSend(project: "p") == nil, "the project's flag applies")
            app.config = try! Wire.decoder.decode(Config.self, from: Data(
                #"{"projects":{"old":{"repo":"/o","prompt_agent":true,"dangerous":true}}}"#.utf8))
            assert(app.dangerousToSend(project: "old") == false,
                   "an older core's prompt_agent project never inherits skip-permissions")
            app.config = nil
            assert(app.newSessionForm(project: "p").agent == "claude", "no config yet: unset is claude")

            // Display names, per-model thinking, hidden models — off a snapshot,
            // which replaces the table; one without `agents` keeps it.
            app.apply(try! Wire.decoder.decode(Snapshot.self, from: Data(#"""
            {"views":{},"agents":[{"name":"claude","models":["default","opus-5","haiku-4"],
              "model_names":{"opus-5":"Opus 5"},"thinking":["default","high","max"],
              "model_thinking":{"opus-5":["default","high","max"],"haiku-4":["default"]}}]}
            """#.utf8)))
            assert(app.agentNames == ["claude"], "a new table replaces the old one")
            app.apply(try! Wire.decoder.decode(Snapshot.self, from: Data(#"{"views":{}}"#.utf8)))
            assert(app.agentNames == ["claude"] && app.hasModelList(for: "claude"), "absent keeps it")
            assert(app.modelLabel("opus-5", agent: "claude") == "Opus 5")
            assert(app.modelLabel("haiku-4", agent: "claude") == "haiku-4", "no name shows the ID")
            assert(app.thinking(for: "claude", model: "haiku-4") == ["default"])
            assert(app.thinking(for: "claude", model: "default") == ["default", "high", "max"])
            app.config = try! Wire.decoder.decode(Config.self, from: Data(
                #"{"excluded_models":{"claude":["haiku-4","default"]}}"#.utf8))
            assert(app.models(for: "claude") == ["default", "opus-5"], "hidden dropped, default kept")
            assert(app.modelRows(for: "claude").map(\.id) == ["opus-5", "haiku-4"], "every named model, default skipped")
            assert(app.modelRows(for: "claude").map(\.hidden) == [false, true])
            var open = app.newSessionForm(project: "")
            open.agent = "claude"
            open.model = "opus-5"
            open.thinking = "max"
            app.clampChoices(of: &open)
            assert(open.model == "opus-5" && open.thinking == "max")
            open.model = "haiku-4"  // hidden under an open form: stays, as the extra entry
            app.keepChoices(of: &open)
            assert(open.model == "haiku-4" && open.modelChoices(app.models(for: "claude"))
                   == ["default", "haiku-4", "opus-5"])
            assert(open.thinking == "default", "haiku-4 offers only default")
            // A preset that leaves the agent alone keeps the model too, even
            // when the same tick dropped it from the list.
            open.model = "dropped"
            app.presetAgent(in: &open)
            assert(open.agent == "claude" && open.model == "dropped")
            app.config = nil

            // Manual reordering is off while the core sorts by last-opened.
            assert(app.canReorder, "no config yet must not disable reordering")
            // ...and off in the folder-first lens, whose rows `move(_:by:)`
            // does not reorder against — see `canReorder`.
            // Restored, because `folderFirst` persists to UserDefaults — a
            // selftest must not reset the user's Group-by-Folder preference.
            let wasFolderFirst = app.folderFirst
            app.folderFirst = true
            app.streamAnswered = false
            assert(app.folderView, "no snapshot yet must hold the folder lens, not flip later")
            app.streamAnswered = true
            assert(app.canReorder, "the preference alone is not the folder lens")
            app.folderRows = [FolderRow(kind: .session, folder: "f", project: "p", id: "a")]
            assert(!app.canReorder, "reordering is off while the folder lens is on screen")
            app.folderRows = []
            app.folderFirst = wasFolderFirst
        }

        // Collapsing a project hides its rows, so ⌘↓/⌘↑ must step past them —
        // a selection landing on a row nobody can see reads as a dead key.
        MainActor.assumeIsolated {
            let app = AppState()
            app.streamAnswered = true  // not the saved Group-by-Folder preference
            // Collapse lives in config now, and `setProject` would send it to a
            // socket — the checks drive the optimistic half directly, over a
            // config decoded here rather than the user's own.
            app.config = try! Wire.decoder.decode(Config.self, from: Data(
                #"{"projects":{"a":{"repo":"/a"},"b":{"repo":"/b"}},"order":["a","b"]}"#.utf8))
            func row(_ project: String, _ name: String) -> Session {
                try! Wire.decoder.decode(Session.self, from: Data(
                    #"{"id":"\#(project):\#(name)","project":"\#(project)","name":"\#(name)"}"#.utf8))
            }
            app.sessions = [row("a", "one"), row("a", "two"), row("b", "three")]
            assert(app.sessionsByProject.map(\.project) == ["a", "b"])

            // The base branch arrives filled in, and follows a project switch.
            app.config?.projects["a"]?.baseBranch = "release/1"
            var form = app.newSessionForm(project: "a")
            assert(form.baseBranch == "release/1", "got \(form.baseBranch.debugDescription)")
            form.project = "b"
            app.applyProject(to: &form)
            assert(form.baseBranch.isEmpty)

            // The Archived toggle swaps the list for the archived ones alone;
            // a search still reaches both.
            app.sessions[1].archived = true
            assert(app.listedSessions.map(\.id) == ["a:one", "b:three"])
            app.showArchived = true
            assert(app.listedSessions.map(\.id) == ["a:two"])
            assert(app.visibleSessions.map(\.id) == ["a:one", "b:three"], "badge and grid keep the working set")
            app.searchQuery = "t"
            assert(app.listedSessions.map(\.id) == ["a:two", "b:three"])
            app.searchQuery = ""
            app.showArchived = false
            app.sessions[1].archived = false

            app.applyProjectCollapsed("a", true)
            assert(!app.projectExpanded("a") && app.projectExpanded("b"))
            assert(app.shownSessions(of: "a", in: app.sessions).isEmpty)
            app.selectedSessionID = "b:three"
            app.selectAdjacentSession(by: 1)
            assert(app.selectedSessionID == "b:three", "the only visible row wraps to itself")

            // A live, selected session does not hold its project open: the
            // collapse hides every row, and ⌘↓ steps to a row that is visible.
            app.views = ["a:two": view("a:two", state: "working")]
            app.attach(row("a", "two"))
            app.selectedSessionID = "a:two"
            assert(app.shownSessions(of: "a", in: app.sessions).isEmpty)
            assert(app.sidebarRows(of: "a", in: app.sessions).isEmpty)
            app.selectAdjacentSession(by: 1)
            assert(app.selectedSessionID == "b:three", "a hidden selection steps to a visible row")
            app.selectedSessionID = "a:two"
            app.selectAdjacentSession(by: -1)
            assert(app.selectedSessionID == "b:three", "hidden selection, stepping up, wraps to the last visible row")
            app.detach(id: "a:two")
            app.views = [:]

            // A search must never be answered by a section the user cannot
            // see, so the query overrides the collapse — and whitespace is not
            // a query, exactly as `matchSessions` reads it.
            app.searchQuery = "one"
            assert(app.projectExpanded("a"))
            app.searchQuery = "   "
            assert(!app.projectExpanded("a"))
            app.searchQuery = ""

            app.applyProjectCollapsed("a", false)
            app.selectAdjacentSession(by: 1)
            assert(app.selectedSessionID == "a:one", "expanded again: back in the rotation")

            // A global folder draws a separate header in each project.
            app.rows["a"] = [Row(folder: "wip"), Row(id: "a:one", folder: "wip"), Row(id: "a:two")]
            app.rows["b"] = [Row(folder: "wip"), Row(id: "b:three", folder: "wip")]
            app.applyProjectCollapsed("b", true)
            let collapsedIDs = app.projectFirstRows.map(\.id)
            assert(collapsedIDs == [
                .project("a"), .folder(project: "a", name: "wip"), .session("a:one"),
                .session("a:two"), .project("b")
            ])
            app.applyProjectCollapsed("b", false)
            assert(app.projectFirstRows.map(\.id) == collapsedIDs + [
                .folder(project: "b", name: "wip"), .session("b:three")
            ])
            app.applyProjectCollapsed("b", true)
            assert(app.projectFirstRows.map(\.id) == collapsedIDs)
            app.applyProjectCollapsed("b", false)

            // With the core's layout in hand the sidebar draws its folders, and
            // ⌘↓ steps past the members a collapsed one is hiding.
            app.rows = ["a": [Row(folder: "wip", collapsed: true),
                              Row(id: "a:one", folder: "wip", hidden: true),
                              Row(id: "a:two")]]
            let drawn = app.sidebarRows(of: "a", in: app.sessions.filter { $0.project == "a" })
            assert(drawn.map(\.id) == ["folder:wip", "a:two"], "\(drawn.map(\.id))")

            app.config = try! Wire.decoder.decode(Config.self, from: Data(#"""
            {"projects":{},"folders":{"wip":{"order":2},"done":{"order":1},"zz":{}}}
            """#.utf8))
            assert(app.folderNames == ["done", "wip", "zz"], "\(app.folderNames)")
            // A session filed under a folder the table has lost still draws a
            // header, so the menu has to offer it — unpositioned, hence last.
            app.sessions[0] = try! Wire.decoder.decode(Session.self, from: Data(
                #"{"id":"a:one","project":"a","name":"one","folder":"orphan"}"#.utf8))
            assert(app.folderNames == ["done", "wip", "orphan", "zz"], "\(app.folderNames)")
            app.selectedSessionID = "a:two"
            app.selectAdjacentSession(by: 1)
            assert(app.selectedSessionID == "b:three", "a hidden member is not in the rotation")

            // No layout from the core (an older one, or the pull path) still
            // lists and reorders — one loose row per session.
            app.rows = [:]
            assert(app.sidebarRows(of: "a", in: app.sessions.filter { $0.project == "a" })
                .map(\.id) == ["a:one", "a:two"])
        }

        // The folder-first lens: folds, ⌘↓ through it, and the drag/drop/archive
        // entry points that must be no-ops (no core to write to here).
        MainActor.assumeIsolated {
            let app = AppState()
            let wasFolderFirst = app.folderFirst, hadSubheaders = app.showFolderProjects
            app.folderFirst = true
            app.showFolderProjects = true
            app.streamAnswered = true
            app.config = try! Wire.decoder.decode(Config.self, from: Data(
                #"{"projects":{"a":{"repo":"/a"}},"order":["a"]}"#.utf8))
            func filed(_ name: String, _ folder: String) -> Session {
                try! Wire.decoder.decode(Session.self, from: Data(
                    #"{"id":"a:\#(name)","project":"a","name":"\#(name)","folder":"\#(folder)"}"#.utf8))
            }
            app.sessions = [filed("one", "w"), filed("two", "")]
            app.folderRows = [FolderRow(kind: .folder, folder: "w"),
                              FolderRow(kind: .project, folder: "w", project: "a"),
                              FolderRow(kind: .session, folder: "w", project: "a", id: "a:one"),
                              FolderRow(kind: .project, project: "a"),
                              FolderRow(kind: .session, project: "a", id: "a:two")]
            assert(app.folderView)
            assert(app.folderSidebarRows.map(\.id) == ["folder:w", "sub:w/a", "a:one", "sub:/a", "a:two"],
                   "\(app.folderSidebarRows.map(\.id))")
            let heldFolds = app.collapsedGroups  // the user's own, loaded from defaults
            app.setFolderProject(folder: "w", project: "a", expanded: false)
            assert(app.collapsedGroups.contains(Layout.groupKey(folder: "w", project: "a")))
            assert(!app.folderSidebarRows.map(\.id).contains("a:one"), "a folded subheader hides its members")
            app.selectedSessionID = "a:one"
            app.selectAdjacentSession(by: 1)
            assert(app.selectedSessionID == "a:two", "a hidden selection steps to a visible row")
            app.setFolderProject(folder: "w", project: "a", expanded: true)
            assert(app.collapsedGroups == heldFolds, "the fold is persisted state: put it back")
            app.selectAdjacentSession(by: -1)
            assert(app.selectedSessionID == "a:one" || app.selectedSessionID == "a:two")
            // The loose block's fold is the core's flag, never the local set.
            app.config?.projects["a"]?.collapsed = true
            assert(app.collapsedGroups.contains(Layout.groupKey(folder: "", project: "a")))
            app.config?.projects["a"]?.collapsed = false

            // Entry points with nothing to do must not start a write.
            assert(!app.drop(["a:one"], into: "w", project: "a"), "already filed there")
            assert(!app.drop(["a:one"], into: "", project: "other"), "another project's loose block")
            assert(!app.drop(["nosuch"], into: "w", project: "a"))
            app.setArchived(project: "a", folder: "w", false)
            app.move([Layout.MoveSlot(session: "a:two", project: "a")], from: IndexSet(integer: 0), to: 1)
            assert(app.busy == nil, "a no-op must not call the core")
            app.folderRows = []
            app.folderFirst = wasFolderFirst
            app.showFolderProjects = hadSubheaders
        }

        // The sidebar's git badges come off the snapshot now — no per-session
        // sweep, and no cache to prune. `git_ok` is the bit that matters: a
        // worktree nobody could stat must draw nothing, not "clean".
        MainActor.assumeIsolated {
            let app = AppState()
            app.streamAnswered = true  // not the saved Group-by-Folder preference
            app.views = [
                "p:a": view("p:a", state: "working", gitOK: true, dirty: true),
                "p:b": view("p:b", state: "working", gitOK: true, unpushed: true),
                "p:c": view("p:c", state: "done", gitOK: true, dirty: true, unpushed: true),
                "p:d": view("p:d", state: "parked"),
            ]
            // The two bits are independent — ± and ↑ are different work in
            // different places, and a row can want both icons at once.
            assert(app.views["p:a"]?.dirty == true && app.views["p:a"]?.unpushed == false)
            assert(app.views["p:b"]?.dirty == false && app.views["p:b"]?.unpushed == true)
            assert(app.views["p:c"]?.dirty == true && app.views["p:c"]?.unpushed == true)
            assert(app.views["p:d"]?.gitOK == false, "unknown is not clean")
            assert(app.gitBadges(for: sample("nosuch")) == nil, "no view is no badge")

            // A fresh on-demand status beats the snapshot's, which the core
            // caches for about a minute: a pane that just committed and pushed
            // must not keep a dirty badge while its own detail pane says clean.
            let dirtyRow = sample("a")
            app.views = [dirtyRow.id: view(dirtyRow.id, state: "working", gitOK: true, dirty: true)]
            assert(app.gitBadges(for: dirtyRow)?.dirty == true)
            app.setStatus(.init(known: true), for: dirtyRow.id)
            assert(app.gitBadges(for: dirtyRow)?.dirty == false, "the fresher answer wins")
            // …only while it is fresh: an old one must yield to the snapshot,
            // or a badge set once outlives the change until the app restarts.
            let later = Date().addingTimeInterval(AppState.statusTTL + 1)
            assert(app.gitBadges(for: dirtyRow, now: later)?.dirty == true, "a stale status must not pin the badge")
            // …but a status nobody could determine is not an answer at all.
            app.setStatus(.init(known: false), for: dirtyRow.id)
            assert(app.gitBadges(for: dirtyRow)?.dirty == true)
        }

        // The delete dialog is one click over a message, so the message is
        // the safeguard: it must never read as "nothing to lose" for a
        // worktree nobody has checked.
        MainActor.assumeIsolated {
            let app = AppState()
            app.streamAnswered = true  // not the saved Group-by-Folder preference
            let s = sample("doomed")

            assert(app.deleteWarning(for: s).contains("Checking"),
                   "an unchecked worktree must not read as clean")

            app.statuses[s.id] = .init(known: true)
            assert(app.deleteWarning(for: s).contains("Nothing uncommitted or unpushed"))

            app.statuses[s.id] = .init(known: true, dirty: true, unpushed: true,
                                       filesChanged: 2, unpushedCommits: 1)
            let warning = app.deleteWarning(for: s)
            assert(warning.hasPrefix("⚠︎ 2 FILES CHANGED\n⚠︎ 1 COMMIT UNPUSHED"), warning)
            assert(warning.contains("removes the worktree"), warning)

            // A check that failed must not read as clean, nor as pending for ever.
            app.statuses[s.id] = nil
            app.statusFailed.insert(s.id)
            assert(app.deleteWarning(for: s).hasPrefix("Couldn't check"), app.deleteWarning(for: s))
            app.setStatus(.init(known: true), for: s.id)
            assert(app.deleteWarning(for: s).hasPrefix("Nothing uncommitted"), "a good answer clears it")

            // A plain project has no worktree to check, so never "Checking…".
            app.statuses[s.id] = nil
            app.config = try! Wire.decoder.decode(Config.self, from: Data(
                #"{"projects":{"\#(s.project)":{"kind":"plain","repo":"/r"}}}"#.utf8))
            assert(app.deleteWarning(for: s).contains("no worktree"), app.deleteWarning(for: s))
            app.config = nil
        }

        // Batch delete: what gets marked, what the batch leaves out, and a
        // sheet that never reads as clean before every check has answered.
        MainActor.assumeIsolated {
            let app = AppState()
            app.streamAnswered = true
            func session(_ name: String, protected: Bool = false) -> Session {
                try! Wire.decoder.decode(Session.self, from: Data(
                    #"{"id":"p:\#(name)","project":"p","name":"\#(name)","protected":\#(protected)}"#.utf8))
            }
            func pr(_ id: String, _ state: String) -> SessionView {
                try! Wire.decoder.decode(SessionView.self, from: Data(
                    #"{"id":"\#(id)","state":"idle","pr":{"state":"\#(state)"}}"#.utf8))
            }
            let merged = session("merged"), closed = session("closed"), open = session("open")
            let guarded = session("guarded", protected: true), bare = session("bare")
            app.sessions = [merged, closed, open, guarded, bare]
            app.views = [merged.id: pr(merged.id, "MERGED"), closed.id: pr(closed.id, "CLOSED"),
                         open.id: pr(open.id, "OPEN"), guarded.id: pr(guarded.id, "MERGED")]
            assert(app.hasFinished)
            assert(app.markFinished() == 2, "merged and closed, not open, protected or PR-less")
            assert(app.marked == [merged.id, closed.id])
            assert(app.targets(closed).map(\.id) == [merged.id, closed.id], "a marked row's menu acts on the batch")
            assert(app.targets(open).map(\.id) == [open.id], "an unmarked row's menu acts on that row alone")

            app.marked.insert(guarded.id)
            assert(app.batchCandidates == [merged.id, closed.id], "a protected mark is left out")
            assert(app.batchSkipped.map(\.id) == [guarded.id])

            let ids = app.batchCandidates
            assert(app.batchChecking(ids))
            assert(app.batchWarning(ids).hasPrefix("Checking 2 worktrees"), app.batchWarning(ids))
            assert(app.batchWarning(ids).contains("“guarded” is protected and stays."))
            assert(app.batchRisk(for: merged.id) == "checking…")

            app.batchChecked = [merged.id, closed.id]
            app.statuses[merged.id] = .init(known: true)
            // closed's fresh check failed, behind a clean status from earlier.
            app.statuses[closed.id] = .init(known: true)
            app.batchFailed = [closed.id]
            assert(!app.batchChecking(ids))
            assert(app.batchRisk(for: merged.id) == nil)
            assert(app.batchRisk(for: closed.id) == "⚠︎ couldn't check", "an unchecked worktree is not clean")
            assert(app.batchWarning(ids).hasPrefix("⚠︎ 1 of them has work"), app.batchWarning(ids))

            app.batchFailed = []
            app.statuses[closed.id] = .init(known: true, dirty: true, filesChanged: 3)
            assert(app.batchRisk(for: closed.id) == "⚠︎ 3 files changed")

            app.deleting = [merged.id]
            assert(!app.listedSessions.contains { $0.id == merged.id }, "a confirmed batch leaves the list at once")
        }

        // A mutation the server refuses is an answer, not a dead socket. It has
        // to reach the user as its own message and leave `connection` exactly
        // where the poll loop left it, or one declined action blanks the
        // sidebar into "Can't reach moomux". `--selftest` runs on the main
        // thread, from MoomuxApp.bootstrap().
        MainActor.assumeIsolated {
            let app = AppState()
            app.streamAnswered = true  // not the saved Group-by-Folder preference
            app.connection = .connected
            app.failed("Rename", MoomuxClient.Failure.server(#"session "x" already exists"#))
            assert(app.actionError == #"Rename failed: session "x" already exists"#,
                   app.actionError ?? "nil")
            assert(app.connection == .connected, "a refused action must not read as a dead socket")
        }
    }

    // MARK: Actions

    /// The one way a write reaches the server. Runs the blocking call off the
    /// main actor, then reloads — `refresh()` is the whole-world poll, so there
    /// is nothing finer-grained to invalidate, and it is what makes a mutation
    /// visible now rather than up to two seconds later.
    ///
    /// A non-nil return replaces `hint`; nil means the action had nothing to
    /// say and leaves whatever is there.
    private func mutate(_ what: String, showsProgress: Bool = true, onSuccess: (() -> Void)? = nil,
                        _ work: @Sendable @escaping (MoomuxClient) throws -> String?) {
        Task {
            if showsProgress { busy = what }
            defer { if showsProgress { busy = nil } }
            do {
                if let hint = try await withoutBlockingTheUI({ [client] in try work(client) }) {
                    self.hint = hint.isEmpty ? nil : hint
                }
                onSuccess?()
                await refresh()
            } catch {
                failed(what, error)
            }
        }
    }

    /// A refused action and an unreachable socket are not the same condition
    /// and must not render the same. This used to be `connection = .down(…)`,
    /// which blanked the whole sidebar into "Can't reach moomux" because one
    /// action was declined — and then the next poll, two seconds later, quietly
    /// put it back, so the server's actual reason flashed past unread.
    /// `connection` belongs to the poll loop and to nothing else.
    private func failed(_ what: String, _ error: Error) {
        actionError = "\(what) failed: \(error.localizedDescription)"
    }

    /// Puts a file where the agent can read it and returns its path for the
    /// prompt: re-encoded if the agent could not read it as it is
    /// (`Attachments.prepare`), then uploaded (`MoomuxClient.saveFile`). Both
    /// off the main actor — decoding a 12MP photo is not free either.
    public func attach(name: String, type: UTType?, data: Data) async throws -> String {
        try await withoutBlockingTheUI { [client] in
            let file = Attachments.prepare(name: name, type: type, data: data)
            guard file.data.count <= MoomuxClient.maxSaveFile else { throw MoomuxClient.Failure.tooLarge }
            return try client.saveFile(name: file.name, data: file.data)
        }
    }

    /// The iPhone pairing link, from the core (off the main actor).
    public func pair() async throws -> Pairing {
        try await withoutBlockingTheUI { [client] in try client.pair() }
    }

    /// Creates a session. One call: the core cuts the worktree and branch,
    /// starts the agent, attaches the PR tag, composes the first prompt
    /// (thinking-level prefix for the agents with no launch flag for it, then
    /// the ticket and PR lines) and types it into the pane.
    ///
    /// All of that used to be replayed here, step by step, and drifting from
    /// the TUI's copy of the same sequence was exactly how `moomux spawn` ended
    /// up storing no prompt at all. The one thing left on this side is
    /// remembering a changed auto-submit toggle, which is a config write and
    /// not part of the transaction.
    ///
    /// `focus` is asked when the create *finishes*, tens of seconds later, so a
    /// front end can decline to move a user who has since gone elsewhere.
    /// The permission flag is the project's (`dangerous` unset), with one
    /// exception for an older core that still serves `prompt_agent`: it never
    /// inherited the project's flag for such a project, so it gets an explicit
    /// false rather than a skip-permissions nobody was asked about. The core
    /// remembers the agent as `last_agent`. The send toggle is never written
    /// back to the config: it overrides `auto_submit_default` for this session
    /// only.
    func dangerousToSend(project: String) -> Bool? {
        config?.projects[project]?.promptAgent == true ? false : nil
    }

    public func create(_ form: NewSessionForm, focus: @escaping @MainActor () -> Bool = { true }) {
        let send = sendFields(form)
        let req = CreateRequest(project: form.project, name: form.name.trimmed, agent: form.agent,
                                branch: form.existingBranch, baseBranch: form.baseBranchToSend,
                                ticket: form.ticket, pr: form.pr,
                                model: send.model, thinking: send.thinking, prompt: form.prompt,
                                autoSubmit: form.autoSubmit,
                                dangerous: dangerousToSend(project: form.project),
                                openCodeAgent: send.openCodeAgent)
        // Before the call, not after: a core that hangs never answers at all.
        promptDraft = form.prompt
        // Not `mutate`: that discards the created `Session`, and selecting it
        // needs the id `createSession` hands back.
        Task {
            busy = "Creating session"
            defer { busy = nil }
            do {
                let (session, hint) = try await withoutBlockingTheUI { [client] in
                    try client.createSession(req)
                }
                if !hint.isEmpty { sessionHints[session.id] = hint }
                // Only if it is still this prompt: a second sheet may have
                // started another one while this create ran.
                if promptDraft == form.prompt { promptDraft = "" }
                await refresh()
                // Per device. `focus` still keeps a jump from detaching a pane.
                if autoFocusNewSession && focus() { selectedSessionID = session.id }
            } catch {
                // Not `failed`: the front end reopens the sheet with this
                // instead of an alert, and falls back to one only when it can't.
                failedCreate = FailedCreate(form: form, error: error.localizedDescription)
            }
        }
    }

    /// Reviewing a session's changes opens `git diff` in a new tmux **window**
    /// of that session, rather than rendering a patch natively — see the
    /// "Deliberately not done" note for why there is no patch viewer here.
    ///
    /// Not through `mutate`: this changes no session state and its answer is a
    /// hint rather than a new row. It *does* go over the socket, so it fails
    /// like any other call when the core is unreachable. Attached, the window
    /// switch shows up in the terminal pane; detached, the hint is the only
    /// signal.
    public func review(_ session: Session) {
        // `Review` on the core, not `tmux new-window` here. This was one of
        // the three places this app reached past the socket; the boundary rule
        // says that is a hole to fix in Go, and it is fixed.
        //
        // Gone with it: the base-branch lookup. The core resolves it —
        // session's own, then the project's, then `main` — so a session
        // created with an explicit `-base` no longer silently diffs against
        // the project default, which the client-side version could not know.
        Task {
            do {
                let hint = try await withoutBlockingTheUI { [client] in
                    try client.review(id: session.id)
                }
                sessionHints[session.id] = hint.isEmpty ? "Opened a review window." : hint
            } catch {
                // A parked session answers "<name> is parked; open it before
                // reviewing" rather than reviving itself — asking for a diff
                // must not relaunch an agent. Surfaced, not swallowed.
                failed("Review", error)
            }
        }
    }

    /// A sideways swipe on an attached pane (`WindowSwipe`). A refusal is
    /// dropped, not alerted: a gesture is often stray, a session with one
    /// window refuses every swipe, and so does a core too old to serve this.
    public func selectWindow(_ id: Session.ID, delta: Int) {
        Task {
            try? await withoutBlockingTheUI { [client] in try client.selectWindow(id: id, delta: delta) }
        }
    }

    /// An external GUI diff tool, run against a session's worktree. Empty
    /// means the feature is off — there is no default, because a command that
    /// does not exist on this machine would only ever fail.
    ///
    /// In `UserDefaults` and not in the shared config: the core serves no such
    /// field, and a macOS app launcher is nothing the TUI could use.
    public var diffTool: String = UserDefaults.standard.string(forKey: diffToolKey) ?? "" {
        didSet { UserDefaults.standard.set(diffTool, forKey: Self.diffToolKey) }
    }

    static let diffToolKey = "diffTool"

    /// Whether creating a session goes to it right away — the Mac selects it in
    /// the sidebar, the phone opens it — rather than staying where you were.
    /// `UserDefaults` for the same reason as `diffTool` — this app's own
    /// front-end behavior, nothing the core or the TUI has any use for.
    public var autoFocusNewSession: Bool = UserDefaults.standard.object(forKey: autoFocusNewSessionKey) as? Bool
        ?? true {
        didSet { UserDefaults.standard.set(autoFocusNewSession, forKey: Self.autoFocusNewSessionKey) }
    }

    static let autoFocusNewSessionKey = "autoFocusNewSession"

    /// Offer "Open in MergeRight" on a session with a PR or Asana ticket, and
    /// send a clicked PR or Asana task link there — a tag or one in a pane —
    /// instead of the browser. Off by default: MergeRight is one person's PR app, not something every
    /// moomux user has. `UserDefaults` for the same reason as `diffTool`.
    public var mergeRightLinks: Bool = UserDefaults.standard.bool(forKey: mergeRightLinksKey) {
        didSet { UserDefaults.standard.set(mergeRightLinks, forKey: Self.mergeRightLinksKey) }
    }

    static let mergeRightLinksKey = "mergeRightLinks"

    /// Draw each project's emoji in the session list, and in the menu bar's
    /// list of waiting sessions — two switches because the menu bar is narrow
    /// and the sidebar is not. `UserDefaults` for the same reason as `diffTool`.
    public var showProjectEmoji: Bool = UserDefaults.standard.object(forKey: showProjectEmojiKey) as? Bool
        ?? true {
        didSet { UserDefaults.standard.set(showProjectEmoji, forKey: Self.showProjectEmojiKey) }
    }

    static let showProjectEmojiKey = "showProjectEmoji"

    public var showMenuBarEmoji: Bool = UserDefaults.standard.object(forKey: showMenuBarEmojiKey) as? Bool
        ?? true {
        didSet { UserDefaults.standard.set(showMenuBarEmoji, forKey: Self.showMenuBarEmojiKey) }
    }

    static let showMenuBarEmojiKey = "showMenuBarEmoji"

    /// Group the sidebar by folder rather than by project. `UserDefaults` for
    /// the same reason as `diffTool`: which way this window is looking at the
    /// same list is not something the core or the TUI has any use for.
    public var folderFirst: Bool = UserDefaults.standard.bool(forKey: folderFirstKey) {
        didSet { UserDefaults.standard.set(folderFirst, forKey: Self.folderFirstKey) }
    }

    static let folderFirstKey = "folderFirst"

    /// In the folder-first lens, a project subheader under each folder. Off,
    /// a folder lists its sessions straight under it, still grouped by
    /// project. `UserDefaults` like `folderFirst`.
    public var showFolderProjects: Bool = UserDefaults.standard.bool(forKey: showFolderProjectsKey) {
        didSet { UserDefaults.standard.set(showFolderProjects, forKey: Self.showFolderProjectsKey) }
    }

    static let showFolderProjectsKey = "showFolderProjects"

    /// Draw the session list on the window's right edge. Mac only; the phone
    /// has no side-by-side sidebar. `UserDefaults` for the same reason as
    /// `diffTool`.
    public var sidebarOnRight: Bool = UserDefaults.standard.bool(forKey: sidebarOnRightKey) {
        didSet {
            UserDefaults.standard.set(sidebarOnRight, forKey: Self.sidebarOnRightKey)
            // Moving the list should show it, not carry over a hide from last time.
            sidebarShown = true
        }
    }

    static let sidebarOnRightKey = "sidebarOnRight"

    /// Whether the right-hand list is open. The left one is AppKit's split
    /// view and keeps its own state; this one is an inspector, which needs a
    /// binding. Stored inverted so a missing key reads as shown.
    public var sidebarShown: Bool = !UserDefaults.standard.bool(forKey: sidebarHiddenKey) {
        didSet { UserDefaults.standard.set(!sidebarShown, forKey: Self.sidebarHiddenKey) }
    }

    static let sidebarHiddenKey = "sidebarHidden"

    #if os(macOS)
    /// ⌃⌘S and every toolbar button that shows or hides the list. On the left
    /// it is AppKit's own split-view action; on the right the list is an
    /// inspector, so it is our flag.
    public func toggleSidebar() {
        if sidebarOnRight {
            sidebarShown.toggle()
        } else {
            NSApp.sendAction(#selector(NSSplitViewController.toggleSidebar(_:)), to: nil, from: nil)
        }
    }
    #endif

    /// Point size for the whole sidebar — headers included, at the same size as
    /// the rows they head. `UserDefaults` for the same reason
    /// as `diffTool` — the core serves no such field and the TUI has no use
    /// for it.
    public var listFontSize: Double = UserDefaults.standard.object(forKey: listFontSizeKey) as? Double
        ?? AppState.systemFontSize {
        didSet { UserDefaults.standard.set(listFontSize, forKey: Self.listFontSizeKey) }
    }

    static let listFontSizeKey = "listFontSize"

    #if os(macOS)
    static let systemFontSize = Double(NSFont.systemFontSize)
    #else
    static let systemFontSize = Double(UIFont.systemFontSize)
    #endif

    /// Font family for the sidebar. Empty means the system font, which is the
    /// default and what every other Mac app's sidebar uses.
    public var listFontFamily: String = UserDefaults.standard.string(forKey: listFontFamilyKey) ?? "" {
        didSet { UserDefaults.standard.set(listFontFamily, forKey: Self.listFontFamilyKey) }
    }

    static let listFontFamilyKey = "listFontFamily"

    /// Every installed family, plus whatever is stored if that font has since
    /// been uninstalled — a Picker whose selection matches no tag renders
    /// blank and writes nothing, the same trap as the theme picker.
    public var fontFamilies: [String] {
        #if os(macOS)
        AppState.fontFamilies(NSFontManager.shared.availableFontFamilies, selected: listFontFamily)
        #else
        []  // no sidebar font picker on a phone; the list is what fills one
        #endif
    }

    nonisolated static func fontFamilies(_ installed: [String], selected: String) -> [String] {
        guard !selected.isEmpty, !installed.contains(selected) else { return installed }
        return [selected] + installed
    }

    /// Never against a remote core: the worktree path names the core's disk,
    /// and a diff tool here would open nothing, or somebody else's checkout.
    public func canOpenDiffTool(_ session: Session) -> Bool {
        !client.isRemote && !AppState.diffToolArguments(diffTool).isEmpty && !session.worktreePath.isEmpty
    }

    /// ponytail: whitespace split, so no shell and therefore no quoting or
    /// injection to get wrong — the cost is that an argument containing a space
    /// arrives as two. Parse quotes if that ever comes up.
    nonisolated static func diffToolArguments(_ command: String) -> [String] {
        command.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    /// The worktree path is appended as the last argument, so `diffier` and
    /// `code --diff` both work as typed. Through `ToolPath` rather than a
    /// shell, since a GUI app's `PATH` would not find `/usr/local/bin`.
    public func openDiffTool(_ session: Session) {
        #if !os(macOS)
        _ = session  // no `Process`, and no GUI diff tool to launch into
        #else
        let argv = AppState.diffToolArguments(diffTool)
        guard let tool = argv.first else { return }
        guard let path = tool.hasPrefix("/") ? tool : ToolPath.find(tool) else {
            actionError = "Diff tool failed: can't find \(tool)."
            return
        }
        let args = Array(argv.dropFirst()) + [session.worktreePath]
        Task {
            do {
                try await withoutBlockingTheUI { _ = try ToolPath.run(path, args) }
            } catch {
                failed("Diff tool", error)
            }
        }
        #endif
    }

    /// Both halves of the edit-session form, in the TUI's order: the rename
    /// first (it no-ops when the name is unchanged, and fails loudly on a
    /// collision, which must stop the agent change too), then the agent.
    public func edit(_ session: Session, name: String, agent: String, dangerous: Bool) {
        mutate("Save session") { client in
            try client.rename(id: session.id, to: name)
            guard agent != session.agentName || dangerous != session.dangerous else { return nil }
            try client.setAgent(id: session.id, agent: agent, dangerous: dangerous)
            return "\(name) will launch \(agent) next time it's opened."
        }
    }

    public func setTags(_ session: Session, ticket: String, pr: String) {
        mutate("Set tags") { try $0.setTags(id: session.id, ticket: ticket, pr: pr); return nil }
    }

    public func setArchived(_ session: Session, _ archived: Bool) { setArchived([session], archived) }
    public func setPinned(_ session: Session, _ pinned: Bool) { setPinned([session], pinned) }
    public func setProtected(_ session: Session, _ protected: Bool) { setProtected([session], protected) }

    // The batch forms are one `mutate` each, so the sidebar refreshes once at
    // the end rather than per session.
    public func setArchived(_ batch: [Session], _ archived: Bool) {
        // Either way they leave the list on screen, and a mark nobody can see
        // would still be in the next ⌘⌫'s batch.
        marked.subtract(batch.map(\.id))
        mutate(archived ? "Archive" : "Unarchive") { client in
            for s in batch { try client.setArchived(id: s.id, archived) }
            return nil
        }
    }

    public func setPinned(_ batch: [Session], _ pinned: Bool) {
        mutate(pinned ? "Pin" : "Unpin") { client in
            for s in batch { try client.setPinned(id: s.id, pinned) }
            return nil
        }
    }

    public func setProtected(_ batch: [Session], _ protected: Bool) {
        mutate(protected ? "Protect" : "Unprotect") { client in
            for s in batch { try client.setProtected(id: s.id, protected) }
            return nil
        }
    }

    /// Sends the project's whole resulting order, worked out from the layout
    /// this window is displaying — see `MoomuxClient.reorderSessions`. A move
    /// with nowhere to go is silence, the same no-op `MoveSession` was.
    public func move(_ session: Session, by delta: Int) {
        let shown = Set(listedSessions.map(\.id))
        guard let order = Layout.reorder(
            layout(of: session.project, in: allSessions(of: session.project)),
            id: session.id, delta: delta, skip: { !shown.contains($0) }
        ) else { return }
        mutate("Move") { try $0.reorderSessions(order); return nil }
    }

    /// A sidebar drag, both apps: `onMove` over the rows the list is drawing,
    /// which either refiles the session or reorders it among its siblings
    /// (`Layout.move`) — or, for a project header, reorders the projects
    /// (`Layout.moveProject`).
    /// `rows` must be the array the `ForEach` drew, not a fresh copy: `from`
    /// and `to` index that one, and a snapshot can land mid-drag. A drag
    /// carries one row, so `from` holds one index.
    public func move(_ rows: [Layout.MoveSlot], from: IndexSet, to: Int) {
        if let from = from.first, rows.indices.contains(from), rows[from].isProjectHeader {
            guard let delta = Layout.moveProject(rows, from: from, to: to,
                                                 order: config?.orderedProjectNames ?? [])
            else { return }
            // One step at a time: the core swaps with the project `delta`
            // away rather than moving past the ones between (measured, a
            // delta of 2 on [a, b, c] gave [c, b, a]).
            let name = rows[from].project
            mutate("Move project") { client in
                for _ in 0..<abs(delta) { try client.moveProject(name: name, delta: delta.signum()) }
                return nil
            }
            return
        }
        guard let from = from.first, rows.indices.contains(from), let id = rows[from].session,
              let session = session(id: id) else { return }
        switch Layout.move(rows, from: from, to: to) {
        case let .file(folder, after, before): file(session, into: folder, after: after, before: before)
        case let .place(after, before): place(session, after: after, before: before)
        case .none: break
        }
    }

    /// Files `session` under `folder` and puts it next to `after` or `before`
    /// in the same `mutate`, so it lands where it was dropped rather than
    /// wherever the core files it. With last-opened sorting there is no order
    /// to write, so it is only filed.
    private func file(_ session: Session, into folder: String, after: String?, before: String?) {
        let group = Set(allSessions(of: session.project).filter { $0.folder == folder }.map(\.id))
            .union([session.id])
        let currentOrder = sessionOrder(of: session.project)
        let order = config?.sortRecentFirst == true ? nil
            : folder.isEmpty
                ? Layout.insert(currentOrder, id: session.id, after: after, before: before)
                : Layout.place(currentOrder, group: group, id: session.id,
                               after: after, before: before)
        mutate(folder.isEmpty ? "Remove from folder" : "Move to folder") { client in
            try client.setSessionFolder(id: session.id, folder: folder)
            if let order { try client.reorderSessions(order) }
            return nil
        }
    }

    /// Reorders `session` among its own folder's sessions of its project
    /// (`Layout.place`), so it works in the folder-first lens too, where Move
    /// Up/Down cannot. Only last-opened sorting turns it off.
    private func place(_ session: Session, after: String?, before: String?) {
        guard config?.sortRecentFirst != true else { return }
        let group = Set(allSessions(of: session.project)
            .filter { $0.folder == session.folder }.map(\.id))
        guard let order = Layout.place(sessionOrder(of: session.project), group: group,
                                       id: session.id, after: after, before: before)
        else { return }
        mutate("Move") { try $0.reorderSessions(order); return nil }
    }

    /// Every session of a project in the order the core lays them out.
    private func sessionOrder(of project: String) -> [String] {
        layout(of: project, in: allSessions(of: project)).filter { !$0.isFolder }.map(\.id)
    }

    // MARK: Folders

    /// Files a session under `folder`, creating it on first use; an empty name
    /// puts the session back at the top level.
    public func setFolder(_ session: Session, to folder: String) { setFolder([session], to: folder) }

    public func setFolder(_ batch: [Session], to folder: String) {
        mutate(folder.isEmpty ? "Remove from folder" : "Move to folder") { client in
            for s in batch { try client.setSessionFolder(id: s.id, folder: folder) }
            return nil
        }
    }

    /// The Mac's drop onto a folder or project header: the payload is a plain
    /// session id, and a session already in `folder` is left alone. Returns
    /// whether the drop meant anything.
    ///
    /// `project` gates only the un-file case (a drop on a *project* header,
    /// `folder` empty), where another project's session has no business
    /// landing. A folder is global, so filing one of project A's sessions into
    /// a folder drawn under project B is a real move.
    public func drop(_ ids: [String], into folder: String, project: String) -> Bool {
        let moved = ids.compactMap(session(id:))
            .filter { $0.folder != folder && (!folder.isEmpty || $0.project == project) }
        guard !moved.isEmpty else { return false }
        mutate(folder.isEmpty ? "Remove from folder" : "Move to folder") { client in
            for session in moved { try client.setSessionFolder(id: session.id, folder: folder) }
            return nil
        }
        return true
    }

    /// Refused when any project already uses the name — one global namespace.
    public func createFolder(name: String) {
        mutate("New folder") { try $0.createFolder(name: name); return nil }
    }

    public func renameFolder(from old: String, to new: String) {
        mutate("Rename folder", onSuccess: { [self] in
            folderProjectCollapsed = Layout.regrouped(folderProjectCollapsed, folder: old, to: new)
        }) {
            try $0.renameFolder(from: old, to: new)
            return nil
        }
    }

    /// Archives or unarchives every session in a folder. One `mutate`, so the
    /// sidebar refreshes once at the end rather than per member; members
    /// already in the wanted state are skipped, which also makes this a no-op
    /// when there is nothing to do.
    /// An empty `project` means every project, which is what a folder header in
    /// the folder-first sidebar is: one folder spanning all of them.
    public func setArchived(project: String, folder: String, _ archived: Bool) {
        let ids = sessions
            .filter { (project.isEmpty || $0.project == project) && $0.folder == folder
                && $0.archived != archived }
            .map(\.id)
        guard !ids.isEmpty else { return }
        mutate(archived ? "Archive folder" : "Unarchive folder") { client in
            for id in ids { try client.setArchived(id: id, archived) }
            return nil
        }
    }

    /// Deletes the folder only — every member is filed back at the top level.
    /// Callers confirm first (`pendingFolderDelete`). Members in *other* projects go with it:
    /// the folder is one global thing, however few of it this project shows.
    public func deleteFolder(name: String) {
        mutate("Delete folder", onSuccess: { [self] in
            folderProjectCollapsed = Layout.regrouped(folderProjectCollapsed, folder: name, to: nil)
        }) { try $0.deleteFolder(name: name); return nil }
    }

    /// Collapsed is one global bit, so this folds the folder in every project
    /// at once.
    public func setFolder(name: String, collapsed: Bool) {
        mutate(collapsed ? "Collapse" : "Expand") {
            try $0.setFolderCollapsed(name: name, collapsed)
            return nil
        }
    }

    // MARK: Projects

    /// The core insists the repo path already be a git repository, and answers
    /// "it isn't" as a sentinel rather than a plain failure — so this is the
    /// one write that can end in a question. `pendingProjectInit` is that
    /// question; `initProject` and `addPlainProject` are its answers.
    public func addProject(name: String, _ project: Project) {
        Task {
            busy = "Add project"
            defer { busy = nil }
            do {
                try await withoutBlockingTheUI { [client] in
                    try client.addProject(name: name, project)
                }
                await refresh()
            } catch MoomuxClient.Failure.notGitRepo {
                pendingProjectInit = PendingProject(name: name, project: project)
            } catch {
                failed("Add project", error)
            }
        }
    }

    /// `mkdir -p`, `git init`, one empty commit, then the project is saved as a
    /// git one — the "i" answer in the TUI's init-choice dialog.
    public func initProject(name: String, _ project: Project) {
        mutate("Init repo") { client in
            try client.initProjectAndAdd(name: name, project)
            return "Initialized a git repo at \(project.repo) and added \(name)."
        }
    }

    /// The "s" answer: no git at all, so no worktrees and no branches — every
    /// session runs in the folder itself.
    public func addPlainProject(name: String, _ project: Project) {
        mutate("Add project") { client in
            try client.addPlainProject(name: name, project)
            return "Added \(name) as a plain folder — no worktrees or branches."
        }
    }

    public func updateProject(name: String, _ project: Project) {
        mutate("Save project") { try $0.updateProject(name: name, project); return nil }
    }

    /// Config only — the repository on disk is untouched. The core refuses
    /// while the project still has sessions, archived ones included, and that
    /// refusal is the message the user sees.
    public func removeProject(name: String) {
        mutate("Remove project") { try $0.removeProject(name: name); return nil }
    }

    public func moveProject(name: String, by delta: Int) {
        mutate("Move project") { try $0.moveProject(name: name, delta: delta); return nil }
    }

    // MARK: Settings
    //
    // Each is one socket call that rewrites one field of the shared config, so
    // a change here shows up in the TUI's settings screen and vice versa.

    public func setAutoSubmitDefault(_ on: Bool) {
        mutate("Save setting") { try $0.setAutoSubmitDefault(on); return nil }
    }

    public func setSortRecentFirst(_ on: Bool) {
        mutate("Save setting") { try $0.setSortRecentFirst(on); return nil }
    }

    public func setAutoTmux(_ on: Bool) {
        mutate("Save setting") { try $0.setAutoTmux(on); return nil }
    }

    public func setTerminalPane(_ on: Bool) {
        mutate("Save setting") { try $0.setTerminalPane(on); return nil }
    }

    /// The TUI's palette, edited from here because it is one config file. This
    /// app draws itself with semantic colors and is unaffected by either value.
    public func setTheme(_ theme: String, appearance: String) {
        mutate("Save theme") { try $0.setTheme(theme, appearance: appearance); return nil }
    }

    /// Attaching is deliberate, never a side effect of selecting a row: a tmux
    /// client sizes the shared window down to its own dimensions for *every*
    /// other client on that session, so auto-attaching would silently squash
    /// the user's iTerm and phone windows as they browsed the list. See
    /// `TerminalPane` for why this is inherent to a plain attach.
    ///
    /// A parked session is revived first rather than refused. Recreating the
    /// tmux session and relaunching the agent is the core's job either way, so
    /// making the user press a different button for it was ceremony — but it is
    /// `EnsureTmux` and not `OpenSession`, because nothing this app does may
    /// make the core open a terminal window — the core is commonly a launchd
    /// daemon with no terminal to open one in.
    public func attach(_ session: Session) { attach(session, started: false) }

    /// A successful fresh start already created tmux. Even if the snapshot
    /// still says parked, attaching must not issue another start operation.
    private func attach(_ session: Session, started: Bool) {
        #if os(macOS)
        // A core on another machine: attach over its `Attach` stream unless
        // this machine's tmux has the session (`AttachRoute`). The check is a
        // `tmux has-session`, so it runs off the main actor, once per attach.
        if client.isRemote {
            Task {
                // Nothing in the check throws; `try?` only satisfies the helper.
                let route = (try? await withoutBlockingTheUI { () -> AttachRoute in
                    let tmux = ToolPath.find("tmux")
                    let local = tmux.map { (try? ToolPath.run($0, ["has-session", "-t", "=" + session.tmuxSession])) != nil }
                    return AttachRoute.decide(remoteCore: true, tmuxFound: tmux != nil, localSession: local)
                }) ?? .remote
                if route == .remote { attachRemotely(session) } else { attachLocally(session, started: started) }
            }
            return
        }
        #endif
        attachLocally(session, started: started)
    }

    public func startFresh(_ session: Session, agent: String) {
        guard busy == nil, !isAlive(session) else { return }
        busy = "Starting fresh with \(agent)"
        Task {
            defer { busy = nil }
            do {
                let hint = try await withoutBlockingTheUI { [client] in
                    try client.startFresh(id: session.id, agent: agent)
                }
                sessionHints[session.id] = hint.isEmpty ? nil : hint
                await refresh()
                attach(self.session(id: session.id) ?? session, started: true)
            } catch {
                failed("Start fresh", error)
            }
        }
    }

    #if os(macOS)
    /// The panes attached over the core's stream, by session. Owned here, not
    /// by the view, for the reason `plainPanes` is: a pane outlives switching
    /// away from it, and only `detach` lets it go.
    @ObservationIgnored public private(set) var remoteAttaches: [Session.ID: RemoteAttach] = [:]

    /// No `EnsureTmux` first, unlike a local attach: the core's `Attach` runs
    /// it, so opening a parked session revives it on the far side.
    private func attachRemotely(_ session: Session) {
        if remoteAttaches[session.id] == nil {
            remoteAttaches[session.id] = RemoteAttach(client: client, sessionID: session.id) { [weak self] in
                self?.detach(id: session.id)
            }
        }
        if !isAlive(session) { reviving.insert(session.id) }
        attachedSessions.insert(session.id)
    }

    /// Whether attaching is possible at all: a remote core needs no tmux here.
    public var canAttach: Bool { client.isRemote || ToolPath.find("tmux") != nil }
    #endif

    private func attachLocally(_ session: Session, started: Bool) {
        guard !started && !isAlive(session) else {
            if started { reviving.insert(session.id) }
            attachedSessions.insert(session.id)
            return
        }
        Task {
            busy = "Starting tmux"
            defer { busy = nil }
            do {
                let hint = try await withoutBlockingTheUI({ [client] in
                    try client.ensureTmux(id: session.id)
                })
                if !hint.isEmpty { sessionHints[session.id] = hint }
                // Attach only once the snapshot agrees the session is live:
                // `SessionTerminal` spawns its `tmux attach` on appear, and a
                // stale "parked" view would also keep the row's dot grey.
                await refresh()
                reviving.insert(session.id)
                attachedSessions.insert(session.id)
            } catch {
                failed("Attach", error)
            }
        }
    }

    /// Unlike merely navigating away in the sidebar, this actually kills
    /// whatever tmux client was kept running for the session.
    public func detach(_ session: Session) { detach(id: session.id) }

    /// `controller = nil` is what kills the client, and it has to be explicit.
    ///
    /// `AppTerminalView` owns the ghostty surface; freeing that closes the pty,
    /// which hangs up the tmux client on the other end. Dropping the view was
    /// the obvious way to get there and **does not work**: measured, the UI
    /// detached and `tmux list-clients` still showed our client, because
    /// something in the package (the display link is the likely holder)
    /// outlives the view and keeps the surface coordinator alive with it. So
    /// the user's iTerm and phone would have stayed letterboxed forever —
    /// exactly the thing detach exists to undo.
    ///
    /// libghostty-spm publishes no `free()`, but assigning `controller` runs
    /// `rebuildIfReady(removingBridgeFrom: oldValue)`, and a non-nil
    /// `previousController` skips the keep-the-surface early return, so the
    /// teardown runs before the rebuild bails on the missing controller. That
    /// is the public spelling of "let go of the pty".
    private func detach(id: Session.ID) {
        attachedSessions.remove(id)
        reviving.remove(id)
        #if os(macOS)
        plainPanes.removeValue(forKey: id)?.controller = nil
        plainDelegates.removeValue(forKey: id)
        // Closing the socket is the detach; tmux keeps the session.
        remoteAttaches.removeValue(forKey: id)?.teardown()
        #endif
    }

    public func killTmux(_ session: Session) { killTmux([session]) }

    public func killTmux(_ batch: [Session]) {
        batch.forEach(detachAndForget)
        mutate("Kill tmux") { client in
            for s in batch { try client.killTmux(id: s.id) }
            return nil
        }
    }

    /// Opens the delete confirmation, and refreshes the worktree status
    /// behind it.
    ///
    /// One dialog, not two: what is at stake belongs in the message, and a
    /// second "are you sure" click is a reflex, not a safeguard. The status is
    /// re-fetched because it is the whole point of the message — it lands a
    /// beat later and the message fills itself in, saying so meanwhile rather
    /// than implying a check that never ran.
    public func askDelete(_ session: Session) {
        pendingDelete = session
        // An old answer must not stand in for the check: "clean" from before
        // the agent's last edit is the one wrong thing this dialog can say.
        statuses[session.id] = nil
        statusFetchedAt[session.id] = nil
        statusFailed.remove(session.id)
        Task { await loadStatus(for: session.id, force: true) }
    }

    public func dismissDelete() { pendingDelete = nil }

    /// What folder Delete says is at stake. A folder is one global thing, so
    /// the count spans every project, archived sessions included — more than
    /// the header the user clicked may be showing. Caps for emphasis, as in
    /// `deleteWarning`.
    public func folderDeleteWarning(for name: String) -> String {
        let n = sessions.filter { $0.folder == name }.count
        let members = n == 0 ? "NO SESSIONS ARE IN IT" : "⚠︎ \(n) SESSION\(n == 1 ? "" : "S") LOSE\(n == 1 ? "S" : "") THIS FOLDER"
        return members + ", ACROSS EVERY PROJECT.\n\nThey are filed back at the top level. "
            + "No session, worktree or branch is removed."
    }

    /// What the delete dialog says is at stake. Pure, so `demo()` can hold it
    /// to saying the three different things it has to say.
    ///
    /// The at-risk work goes first, one flagged line each — this is a
    /// single-click destructive dialog, so what is lost has to be the first
    /// thing read, not a clause in a paragraph. Upper case rather than
    /// markdown bold: an alert's message renders `**…**` at the same weight as
    /// everything else (measured), so caps are the only emphasis it has.
    /// `changeSummary` is split rather than re-derived: one place still
    /// decides the wording.
    public func deleteWarning(for session: Session) -> String {
        let tail = "Kills tmux, removes the worktree at \(session.worktreePath), "
            + "and deletes the branch if moomux made it."
        if config?.projects[session.project]?.isPlain == true {
            return "This project has no worktree, so there is nothing to check.\n\n"
                + "Kills tmux and removes the session."
        }
        guard let status = statuses[session.id], status.known else {
            if statusFailed.contains(session.id) || statuses[session.id] != nil {
                return "Couldn't check \(session.worktreePath) for uncommitted or unpushed work. "
                    + "Anything not pushed is lost.\n\n" + tail
            }
            return "Checking \(session.worktreePath) for uncommitted or unpushed work…\n\n"
                + tail
        }
        let lines = status.changeSummary.split(separator: ", ").map { "⚠︎ \($0.uppercased())" }
        guard !lines.isEmpty else { return "Nothing uncommitted or unpushed.\n\n" + tail }
        return lines.joined(separator: "\n") + "\n\nThat work goes with it. " + tail
    }

    public func delete(_ session: Session) {
        detachAndForget(session)
        mutate("Delete") { try $0.deleteSession(id: session.id) }
    }

    // MARK: Batch delete

    /// `internal/tui`'s `markFinished`: every session, in every project and
    /// archived ones included, whose PR merged or closed and that is not
    /// protected. Pure, for `demo()`.
    nonisolated static func finished(_ sessions: [Session],
                                     views: [Session.ID: SessionView]) -> [Session.ID] {
        sessions.filter { s in
            guard !s.protected, let state = views[s.id]?.pr?.state else { return false }
            return state == "MERGED" || state == "CLOSED"
        }.map(\.id)
    }

    /// Adds the finished sessions to `marked`; returns how many it found.
    @discardableResult
    public func markFinished() -> Int {
        let ids = Self.finished(sessions, views: views)
        marked.formUnion(ids)
        return ids.count
    }

    /// Disables "Merged or Closed" when it would find nothing: neither app has
    /// anywhere to say so (`hint` draws only in the selected session's detail).
    public var hasFinished: Bool { !Self.finished(sessions, views: views).isEmpty }

    /// The marked sessions that still exist and are not protected, in store
    /// order. A session protected after it was marked drops out here.
    public var batchCandidates: [Session.ID] {
        sessions.filter { marked.contains($0.id) && !$0.protected }.map(\.id)
    }

    /// The marked sessions the batch leaves alone because they are protected.
    public var batchSkipped: [Session] {
        sessions.filter { marked.contains($0.id) && $0.protected }
    }

    /// Opens the batch delete sheet and runs a fresh check on every session in
    /// it, eight at a time. Delete stays disabled until every check answers —
    /// the sheet lists what is at stake, so it must not be agreed to blind.
    public func askDeleteMarked() {
        let ids = batchCandidates
        guard !ids.isEmpty else { return }
        pendingBatchDelete = ids
        batchChecked = []
        batchFailed = []
        Task {
            // ponytail: fixed fan-out of 8, the TUI's — local git only, and it
            // keeps a 100-session batch from starting 100 at once.
            await withTaskGroup(of: (Session.ID, MoomuxClient.SessionStatus?).self) { group in
                var next = ids.makeIterator()
                func add() {
                    guard let id = next.next() else { return }
                    group.addTask { [client] in
                        (id, try? await withoutBlockingTheUI { try client.status(id: id) })
                    }
                }
                for _ in 0..<8 { add() }
                while let (id, status) = await group.next() {
                    // A sheet closed or reopened on another batch meanwhile.
                    guard pendingBatchDelete == ids else { continue }
                    if let status { setStatus(status, for: id) } else { batchFailed.insert(id) }
                    batchChecked.insert(id)
                    add()
                }
            }
        }
    }

    public func dismissBatchDelete() { pendingBatchDelete = nil }

    /// Whether a row draws as selected: the multi-selection while there is
    /// one, else the single selection.
    public func isSelected(_ id: Session.ID) -> Bool {
        marked.isEmpty ? selectedSessionID == id : marked.contains(id)
    }

    /// What a session menu acts on: the whole multi-selection when `session`
    /// is in it, as Finder's menu does, else `session` alone. Store order.
    public func targets(_ session: Session) -> [Session] {
        marked.count > 1 && marked.contains(session.id)
            ? sessions.filter { marked.contains($0.id) } : [session]
    }

    public func batchChecking(_ ids: [Session.ID]) -> Bool {
        !batchChecked.isSuperset(of: ids)
    }

    /// One session's line in the batch sheet: nil when there is nothing to
    /// lose, "checking…" until its check answers, and a flagged line when
    /// there is work at risk *or* the check could not tell — a worktree nobody
    /// could check must not read as clean.
    public func batchRisk(for id: Session.ID) -> String? {
        guard batchChecked.contains(id) else { return "checking…" }
        guard !batchFailed.contains(id), let status = statuses[id], status.known else {
            return "⚠︎ couldn't check"
        }
        let summary = status.changeSummary
        return summary.isEmpty ? nil : "⚠︎ " + summary
    }

    /// The sheet's footer: what is at stake across the batch, then what
    /// deleting does.
    public func batchWarning(_ ids: [Session.ID]) -> String {
        let tail = "Kills their tmux, removes their worktrees, and deletes the branches moomux made."
        var lines: [String] = []
        if batchChecking(ids) {
            lines.append("Checking \(ids.count) worktrees for uncommitted or unpushed work…")
        } else {
            let risky = ids.filter { batchRisk(for: $0) != nil }.count
            lines.append(risky == 0 ? "Nothing uncommitted or unpushed."
                : "⚠︎ \(risky) of them \(risky == 1 ? "has" : "have") work that goes with it.")
        }
        lines.append(tail)
        let skipped = batchSkipped
        if !skipped.isEmpty {
            lines.append(skipped.count == 1 ? "“\(skipped[0].name)” is protected and stays."
                : "\(skipped.count) protected sessions stay.")
        }
        return lines.joined(separator: "\n\n")
    }

    /// Deletes the batch one session after another — they share a repo's
    /// worktree and ref locks, as in the TUI. The rows leave the list at once;
    /// one that fails to delete comes back and is named in the error.
    public func deleteBatch(_ ids: [Session.ID]) {
        pendingBatchDelete = nil
        // The protected ones too: left marked, they would come back ticked.
        marked = []
        let doomed = ids.compactMap { session(id: $0) }
        doomed.forEach(detachAndForget)
        deleting.formUnion(ids)
        Task {
            busy = "Deleting \(doomed.count) sessions"
            defer { busy = nil }
            var failures: [String] = []
            var failedIDs: Set<Session.ID> = []
            var hints: [String] = []
            for s in doomed {
                do {
                    let hint = try await withoutBlockingTheUI { [client] in try client.deleteSession(id: s.id) }
                    if !hint.isEmpty { hints.append(hint) }
                } catch {
                    failures.append("\(s.name): \(error.localizedDescription)")
                    failedIDs.insert(s.id)
                }
            }
            // Only the failures come back now. The rest stay hidden until a
            // snapshot without them lands (`adopt`), or they would flash back.
            deleting.subtract(failedIDs)
            await refresh()
            if !hints.isEmpty { hint = hints.joined(separator: "\n") }
            if !failures.isEmpty {
                actionError = "Couldn't delete \(failures.count) of \(doomed.count):\n"
                    + failures.joined(separator: "\n")
            }
        }
    }

    /// Killing or deleting a session must not leave its tmux client running
    /// in the pool, whether or not it's the one currently showing.
    private func detachAndForget(_ session: Session) {
        detach(session)
        if selectedSessionID == session.id { selectedSessionID = nil }
    }
}

/// Every `MoomuxClient` call is a blocking socket read. Running one on the main
/// actor freezes the window for as long as the Go side takes — which, for
/// anything touching git or tmux, is seconds.
private func withoutBlockingTheUI<T: Sendable>(
    _ work: @Sendable @escaping () throws -> T
) async throws -> T {
    try await Task.detached(priority: .userInitiated, operation: work).value
}

// MARK: - Flow checks

extension AppState {
    /// Runs the store's asynchronous flows end to end against `FakeCore`,
    /// including the main-actor tasks and their socket calls.
    public static func flowsDemo() {
        let core = FakeCore()
        // One answer for every one-shot call: the session the stream will
        // also serve (so a racing pull adopts nothing new), and a dirty
        // worktree for the delete dialog.
        _ = core.requests(answering: #"{"result":{"cfg":{},"sessions":[{"id":"p:a","name":"a","project":"p","#
                                     + #""worktree_path":"/w/a"}],"ok":true,"dirty":true,"files":2}}"#) {}
        let app = AppState(client: MoomuxClient(socketPath: core.path))
        let a = try! Wire.decoder.decode(Session.self, from: Data(
            #"{"id":"p:a","name":"a","project":"p","worktree_path":"/w/a"}"#.utf8))

        // MARK: Delete

        // The dialog opens at once and says it is checking — a worktree nobody
        // has looked at must never read as clean — then fills in from a fresh
        // status, at-risk work first.
        app.selectedSessionID = a.id
        assert(app.deleteWarning(for: a).hasPrefix("Checking /w/a"), app.deleteWarning(for: a))
        // A cached answer is up to a minute old, and this one says clean: the
        // dialog must not trust it.
        app.statuses[a.id] = MoomuxClient.SessionStatus(known: true)
        app.askDelete(a)
        assert(app.pendingDelete == a)
        assert(FakeCore.spin { app.statuses[a.id]?.filesChanged == 2 },
               "askDelete must re-fetch the worktree status, not reuse a cached one")
        assert(core.count("WorktreeStatus") == 1 && core.count("ChangeSummary") == 1)
        assert(app.deleteWarning(for: a).hasPrefix("⚠︎ 2 FILES CHANGED\n"), app.deleteWarning(for: a))

        assert(app.folderDeleteWarning(for: "nope").hasPrefix("NO SESSIONS"), app.folderDeleteWarning(for: "nope"))
        app.delete(a)
        assert(app.selectedSessionID == nil, "a deleted session cannot stay selected")
        assert(FakeCore.spin { core.count("DeleteSession") == 1 && app.busy == nil }, "delete must reach the core")
        assert(core.log.contains(#"{"args":{"id":"p:a"},"method":"DeleteSession"}"#))
        assert(app.actionError == nil)
        // A refusal is the core's words in the action alert — not a dropped
        // connection, which would blank the sidebar.
        core.on("DeleteSession") { try? $0.write(Data(#"{"err":"worktree is locked"}"#.utf8)) }
        app.delete(a)
        assert(FakeCore.spin { app.actionError != nil })
        assert(app.actionError == "Delete failed: worktree is locked", app.actionError ?? "")
        assert(!app.connection.isDown)

        // MARK: Start fresh

        let freshCore = FakeCore()
        let starter = AppState(client: MoomuxClient(socketPath: freshCore.path))
        _ = freshCore.requests(answering: #"{"result":{"cfg":{},"sessions":[{"id":"p:a","name":"a","project":"p"}]}}"#) {}
        let startReply = DispatchSemaphore(value: 0)
        freshCore.on("StartFresh") { socket in
            _ = startReply.wait(timeout: .now() + 5)
            try? socket.write(Data(#"{"result":{"hint":"fresh conversation"}}"#.utf8))
        }
        starter.startFresh(a, agent: "codex")
        starter.startFresh(a, agent: "claude")
        assert(starter.busy != nil, "disable repeated starts before the task gets scheduled")
        assert(FakeCore.spin { freshCore.count("StartFresh") == 1 })
        assert(starter.attachedSessions.isEmpty, "do not attach before the core has started tmux")
        startReply.signal()
        assert(FakeCore.spin { starter.busy == nil && starter.attachedSessions.contains(a.id) })
        assert(freshCore.count("StartFresh") == 1, "a repeated click must not start another conversation")
        assert(freshCore.log.contains(#"{"args":{"agent":"codex","id":"p:a"},"method":"StartFresh"}"#))
        assert(freshCore.count("EnsureTmux") == 0 && freshCore.count("SetSessionAgent") == 0,
               "a stale parked snapshot must not trigger an ordinary revival")
        assert(starter.sessionHints[a.id] == "fresh conversation")
        starter.detach(a)
        freshCore.on("StartFresh") {
            try? $0.write(Data(#"{"err":"unknown method \"StartFresh\""}"#.utf8))
        }
        starter.startFresh(a, agent: "claude")
        assert(FakeCore.spin { starter.busy == nil })
        assert(starter.actionError?.contains("too old") == true)
        assert(starter.attachedSessions.isEmpty && freshCore.count("EnsureTmux") == 0,
               "an old core must refuse, never quietly resume the old conversation")
        let ownershipError = "cannot verify ownership of the new codex conversation; resume it explicitly in the agent or use Start fresh"
        freshCore.on("EnsureTmux") {
            let reply = try! JSONSerialization.data(withJSONObject: ["err": ownershipError])
            try? $0.write(reply)
        }
        starter.actionError = nil
        starter.attach(a)
        assert(FakeCore.spin { freshCore.count("EnsureTmux") == 1 && starter.busy == nil })
        assert(starter.actionError == "Attach failed: \(ownershipError)",
               "an unowned conversation must surface the core's refusal verbatim")
        assert(starter.attachedSessions.isEmpty && !starter.reviving.contains(a.id),
               "a refused resume must not attach or pretend it is reviving")
        assert(freshCore.count("StartFresh") == 2 && freshCore.count("SetSessionAgent") == 0,
               "a refused resume must not silently replace the conversation")
        starter.views[a.id] = try! Wire.decoder.decode(SessionView.self, from: Data(
            #"{"id":"p:a","state":"working"}"#.utf8))
        starter.startFresh(a, agent: "claude")
        assert(starter.busy == nil, "a live session cannot be restarted")

        // Hold a model save in flight to check that it never inserts a
        // progress item beside the usage badge, then let Settings refresh.
        let modelSave = FakeCore()
        let saveReply = DispatchSemaphore(value: 0)
        modelSave.on("SetModelExcluded") { socket in
            _ = saveReply.wait(timeout: .now() + 5)
            try? socket.write(Data(#"{"result":{}}"#.utf8))
        }
        modelSave.on("Config") {
            try? $0.write(Data(#"{"result":{"cfg":{"excluded_models":{"claude":["haiku-4"]}}}}"#.utf8))
        }
        let settings = AppState(client: MoomuxClient(socketPath: modelSave.path))
        settings.setModelExcluded(agent: "claude", model: "haiku-4", hidden: true)
        assert(FakeCore.spin { modelSave.count("SetModelExcluded") == 1 })
        assert(settings.busy == nil, "model toggles must not change the toolbar")
        saveReply.signal()
        assert(FakeCore.spin { settings.config?.excludedModels["claude"] == ["haiku-4"] })

        modelSave.on("SetAgentExcluded") {
            try? $0.write(Data(#"{"err":"at least one agent must stay visible"}"#.utf8))
        }
        settings.setAgentExcluded("claude", hidden: true)
        assert(FakeCore.spin { settings.actionError == "Save setting failed: at least one agent must stay visible" })
        assert(settings.hiddenAgents.isEmpty && settings.agentNames == ["claude"])
        assert(modelSave.log.contains(#"{"args":{"agent":"claude","on":true},"method":"SetAgentExcluded"}"#))

        // MARK: Create

        // A refused create keeps the whole form and the core's words, and the
        // prompt draft outlives the sheet and the app. Its own defaults suite:
        // this must not touch a real draft.
        let suite = "moomux-selftest-\(getpid())"
        let drafts = UserDefaults(suiteName: suite)!
        defer { drafts.removePersistentDomain(forName: suite) }
        let creator = AppState(client: MoomuxClient(socketPath: core.path), defaults: drafts)
        assert(creator.openNewSessionForm(project: "p").0.prompt.isEmpty)
        var sent = creator.openNewSessionForm(project: "p").0
        sent.agent = "claude"
        sent.prompt = "A long prompt\nthat must survive."
        sent.baseBranch = "nope"
        func refuse(_ reason: String) {
            core.on("CreateSession") { try? $0.write(Data(#"{"err":"\#(reason)"}"#.utf8)) }
        }
        let refusals = [
            // The base branch typed into the form, and a project's stale one.
            "base branch nope does not exist: fix the base branch field, or clear it to use the project's main",
            "base branch gone does not exist: set a base branch that still exists in the project's settings",
            "worktree folder /w/x already exists",
            "branch alan/missing does not exist",
        ]
        for reason in refusals {
            refuse(reason)
            creator.create(sent)
            assert(creator.promptDraft == sent.prompt, "the draft is saved before the call")
            assert(FakeCore.spin { creator.failedCreate != nil }, "no refusal for \(reason)")
            let (back, error) = creator.openNewSessionForm(project: "elsewhere")
            assert(back == sent, "a refused create must give back the form as sent")
            assert(error == reason, "the core's words, verbatim: \(error ?? "nil")")
            assert(creator.failedCreate == nil, "taken once")
            assert(NewSessionForm.blamesBaseBranchField(reason) == (reason == refusals[0]))
            assert(creator.actionError == nil, "the sheet says it, not an alert")
        }
        assert(core.log.last?.contains(#""BaseBranch":"nope""#) == true, "an edited base branch is sent")
        // A core that hangs up mid-create, and one that is not there at all.
        core.on("CreateSession") { _ in }
        creator.create(sent)
        assert(FakeCore.spin { creator.failedCreate != nil })
        assert(creator.failedCreate?.error == MoomuxClient.Failure.emptyResponse.errorDescription)
        assert(creator.failedCreate?.form == sent)
        creator.failedCreate = nil
        let orphan = AppState(client: MoomuxClient(socketPath: "/tmp/mmx-nobody-\(getpid()).sock"), defaults: drafts)
        orphan.create(sent)
        assert(FakeCore.spin { orphan.failedCreate != nil }, "an unreachable core must still give the form back")
        assert(orphan.failedCreate?.form == sent)
        // The draft outlives the app: a fresh store over the same defaults has it.
        assert(AppState(client: creator.client, defaults: drafts).openNewSessionForm(project: "p").0.prompt
               == sent.prompt)
        // Success clears it — unless another sheet has since typed a new one.
        core.on("CreateSession") {
            try? $0.write(Data(#"{"result":{"session":{"id":"p:n","name":"n","project":"p"}}}"#.utf8))
        }
        creator.create(sent)
        creator.promptDraft = "the next one"
        assert(FakeCore.spin { core.count("CreateSession") == refusals.count + 2 && creator.busy == nil })
        assert(creator.promptDraft == "the next one", "a newer draft must survive an older create")
        creator.create(sent)
        assert(FakeCore.spin { creator.promptDraft.isEmpty && creator.busy == nil }, "a success clears its draft")
        assert(creator.failedCreate == nil)

        // MARK: Watch

        // First connection: a snapshot, a watcher error once (a half-written
        // status file — must not flash), the same error again (real — must
        // show), then the core goes away. Second: a core too old for derived
        // state, which must not blank the list. Each step waits for the test,
        // and changes the view so the test can see it landed.
        final class Script: @unchecked Sendable {
            let step = DispatchSemaphore(value: 0)
            var connections = 0
        }
        let script = Script()
        func snapshot(_ state: String, err: String? = nil) -> Data {
            let errKey = err.map { #","err":"\#($0)""# } ?? ""
            return Data((#"{"sessions":[{"id":"p:a","name":"a","project":"p","worktree_path":"/w/a"}],"#
                         + #""views":{"p:a":{"id":"p:a","state":"\#(state)"}}\#(errKey)}"# + "\n").utf8)
        }
        let first = [snapshot("working"), snapshot("needs-input", err: "boom"), snapshot("done", err: "boom")]
        core.on("Watch") { socket in
            script.connections += 1
            if script.connections == 1 {
                for line in first {
                    try? socket.write(line)
                    script.step.wait()
                }
            } else {
                try? socket.write(Data((#"{"sessions":[]}"# + "\n").utf8))
                _ = try? socket.readChunk()  // held until the app hangs up
            }
        }
        app.start()
        defer { app.stop() }
        assert(FakeCore.spin { app.views[a.id]?.state == .working }, "the first snapshot must land")
        assert(app.sessions.map(\.id) == [a.id] && app.statusError == nil)
        script.step.signal()
        assert(FakeCore.spin { app.views[a.id]?.state == .needsInput })
        assert(app.statusError == nil, "one watcher error is the self-clearing race")
        script.step.signal()
        assert(FakeCore.spin { app.views[a.id]?.state == .done })
        assert(app.statusError == "boom", "the same error twice is real")
        script.step.signal()
        assert(FakeCore.spin { app.statusError?.hasPrefix("status stream lost") == true },
               "a dropped stream says so: \(app.statusError ?? "nil")")
        assert(FakeCore.spin { app.statusError?.contains("too old") == true },
               "the loop must reconnect, and say when the core is too old: \(app.statusError ?? "nil")")
        assert(script.connections == 2)
        assert(app.sessions.map(\.id) == [a.id], "an old core's empty snapshot must not blank the list")

        // A refresh a write started must not land after `stop()`.
        let gone = AppState(client: MoomuxClient(socketPath: core.path))
        gone.start()
        gone.stop()
        Task { await gone.refresh() }
        _ = FakeCore.spin(0.5) { !gone.sessions.isEmpty }
        assert(gone.sessions.isEmpty, "a stopped store must not adopt a late answer")
    }
}
