import AppKit
import SwiftUI
import MoomuxKit

@main
struct MoomuxApp: App {
    @State private var app = MoomuxApp.bootstrap()

    /// A property initialiser is the earliest hook a SwiftUI `App` gives us,
    /// and `--selftest` has to exit before any window comes up.
    @MainActor
    private static func bootstrap() -> AppState {
        SelfTest.runIfRequested() // exits the process when --selftest is passed
        GhosttyResourceBundle.warm() // before any TerminalController
        // CI's Bundle.module check: warm() takes the process down if a bundle
        // does not resolve, so reaching this line is the pass.
        if CommandLine.arguments.contains("--warm-check") { exit(0) }
        NoAskSiri.install()
        PreviewFile.clear() // fetched files from earlier runs
        return AppState(client: client())
    }

    /// `--socket <path>` first, then a core on another machine
    /// (`coreHost`/`corePort` — `defaults write`, or `-coreHost` on the launch
    /// line, the phone's keys), then the default socket. A remote core's panes
    /// attach over its `Attach` stream unless this machine's tmux has the
    /// session (`AttachRoute`).
    private static func client() -> MoomuxClient {
        if let socket = socketPathArgument() { return MoomuxClient(socketPath: socket) }
        let defaults = UserDefaults.standard
        if let host = defaults.string(forKey: "coreHost")?.trimmingCharacters(in: .whitespaces),
           !host.isEmpty {
            // `integer(forKey:)`: a launch-argument value arrives as a string.
            let port = defaults.integer(forKey: "corePort")
            let valid = (1...65535).contains(port) ? port : MoomuxClient.tailnetPort
            return MoomuxClient(endpoint: .tcp(host: host, port: UInt16(valid)))
        }
        return MoomuxClient(socketPath: MoomuxClient.defaultSocketPath)
    }

    /// `--socket <path>`, matching `moomux serve -socket` / `moomux ui -socket`.
    private static func socketPathArgument() -> String? {
        let args = CommandLine.arguments
        guard let flag = args.firstIndex(of: "--socket"), args.indices.contains(flag + 1) else {
            return nil
        }
        return args[flag + 1]
    }

    var body: some Scene {
        Window("moomux", id: "main") {
            RootView().environment(app)
        }
        .defaultSize(width: 900, height: 620)
        .commands {
            SessionCommands(app: app)
        }

        MenuBarExtra {
            MenuBarContent().environment(app)
        } label: {
            // The count is the payload: it is what makes this worth having
            // over the TUI, which cannot be seen from another app.
            MenuBarIcon.image
            if app.needsInputCount > 0 { Text("\(app.needsInputCount)") }
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu bar glyph: the same cow-terminal face as `AppIcon.icns`, reduced
/// to a template silhouette (eyes and the ">_" prompt nose are transparent
/// holes cut with an evenodd fill) so AppKit tints it for light/dark menu
/// bars automatically.
private enum MenuBarIcon {
    static let image: Image = {
        guard let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "svg"),
              let nsImage = NSImage(contentsOf: url) else {
            return Image(systemName: "cup.and.saucer")
        }
        nsImage.isTemplate = true
        nsImage.size = NSSize(width: 18, height: 18)
        return Image(nsImage: nsImage)
    }()
}

/// The row-level writes, so every one of them has a keyboard shortcut and is
/// reachable without a right-click.
///
/// Each button is disabled on its own: `Commands` has no `.disabled`, and
/// applying one to a `CommandMenu` does not compile.
struct SessionCommands: Commands {
    let app: AppState

    /// The row the menu acts on. The context menu uses the row that was
    /// clicked; the menu bar has only the selection to go on.
    @MainActor
    private var selected: Session? {
        // Over every session, not the visible slice: a search can select an
        // archived row and the menu has to keep acting on it.
        app.session(id: app.selectedSessionID)
    }

    /// The multi-selection while there is one, else the selection.
    @MainActor
    private var batch: [Session] {
        app.marked.isEmpty ? selected.map { [$0] } ?? [] : app.sessions.filter { app.marked.contains($0.id) }
    }

    /// A menu key equivalent is offered before the focused text view sees it.
    /// With one focused, hand the keystroke back as its own editing command
    /// (nil swallows it) and report true so the session action is skipped.
    @MainActor
    private func textHasFocus(_ edit: Selector? = nil) -> Bool {
        guard let tv = NSApp.keyWindow?.firstResponder as? NSTextView else { return false }
        if let edit { tv.doCommand(by: edit) }
        return true
    }

    /// The write actions and sheet openers do nothing behind a sheet or
    /// while a text field has the keyboard.
    @MainActor
    private var blocked: Bool { app.sheet != nil || textHasFocus() }

    var body: some Commands {
        // Replacing .newItem drops the dead "New Window" AppKit puts there for
        // a single-Window scene, so ⌘N means the only thing it can mean.
        CommandGroup(replacing: .newItem) {
            Button("New Session…") { if !blocked { app.sheet = .create } }
                .keyboardShortcut("n")
        }
        // ⌘, is where every Mac app keeps this, and replacing the group is
        // what puts it in the app menu rather than in a menu of our own. A
        // sheet and not a `Settings` scene: `app.sheet` is how every other form
        // here is opened, and one path is fewer than two.
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { if !blocked { app.sheet = .settings } }
                .keyboardShortcut(",", modifiers: .command)
        }
        // AppKit adds ⌥⌘Q "Quit and Keep Windows" as Quit's alternate, and
        // SwiftUI drops it whenever it rebuilds the main menu (state this
        // menu reads changing, as the first snapshot does). AppKit re-adds it
        // only while the menu is opening, after sizing it, so that open drew
        // an empty row at the bottom. Declared here, the alternate is part of
        // what SwiftUI builds, and AppKit, finding one, adds none of its own.
        // Below 15 there is no `modifierKeyAlternate`, and the row stays.
        if #available(macOS 15, *) {
            CommandGroup(replacing: .appTermination) {
                Button("Quit Moomux") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
                    .modifierKeyAlternate(.option) {
                        Button("Quit and Keep Windows") { NSApp.terminate(nil) }
                            .keyboardShortcut("q", modifiers: [.command, .option])
                    }
            }
        }
        // SwiftUI gives `NavigationSplitView` a toolbar button and no menu
        // item, and a shortcut needs a menu item — so ⌃⌘S, the system-wide
        // spelling of this, did nothing at all. `replacing:`, not `after:`:
        // `after:` leaves two items sharing the one shortcut and SwiftUI
        // silently remaps ours to ⌥⌘S, so the menu advertises ⌃⌘S beside an
        // item that does nothing. The group still has to be declared — with no
        // `.sidebar` group the View menu holds only Enter Full Screen.
        //
        // The action goes to AppKit rather than through a `columnVisibility`
        // binding, because the binding only ever hid: SwiftUI writes its own
        // value back after collapsing the column, so the next press computed
        // "hide" again and the sidebar never came back. The toolbar button was
        // unaffected all along because it is this same responder-chain action.
        // With the list on the right it is an inspector, not a split-view
        // sidebar, and `toggleSidebar()` flips a flag instead; the right-hand
        // toolbar button calls the same function, so the two still agree.
        //
        // "Toggle", not "Hide"/"Show": a `Commands` body is not re-evaluated
        // when an `@Observable` it reads changes, so a computed title is read
        // once at launch and lies from then on.
        CommandGroup(replacing: .sidebar) {
            Button("Toggle Sidebar") { app.toggleSidebar() }
            .keyboardShortcut("s", modifiers: [.control, .command])
            // How the sidebar is grouped is a View-menu question, and a folder
            // glyph in the toolbar does not say what it does. The shortcut
            // lives here rather than on that toolbar toggle for the same reason
            // ⌘N lives on the File item: two views claiming one shortcut is
            // ambiguous, and only one of them wins.
            // `folderView`, not `folderFirst`, for the reason the toolbar
            // toggle uses it: the item names the swap the list can actually do.
            Button(app.folderView ? "Group by Project" : "Group by Folder") {
                app.folderFirst = !app.folderView
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            // A core too old to send the folder-first layout has none to draw.
            .disabled(app.folderRows.isEmpty)
        }
        // Replaces "Moomux Help", which has no help book behind it and could
        // only say help isn't available.
        CommandGroup(replacing: .help) {
            Button("What's New in Moomux") { app.sheet = .whatsNew(history: true) }
                .disabled(WhatsNew.releases.isEmpty && app.coreWhatsNew?.releases.isEmpty != false)
            Button("Acknowledgements") { app.sheet = .acknowledgements }
                .disabled(Acknowledgements.text.isEmpty)
        }
        CommandMenu("Session") {
            // The sidebar List's own up/down-arrow navigation stops working
            // the moment a terminal pane has focus (it always takes first
            // responder on attach, so typing works without a click first) —
            // these are the equivalent of `PaneCommands` for the sidebar.
            Button("Next Session") {
                if app.sheet != nil || textHasFocus(#selector(NSResponder.moveToEndOfDocument(_:))) { return }
                app.selectAdjacentSession(by: 1)
            }
                .keyboardShortcut(.downArrow, modifiers: .command)
                .disabled(app.sessionsByProject.isEmpty)
            Button("Previous Session") {
                if app.sheet != nil || textHasFocus(#selector(NSResponder.moveToBeginningOfDocument(_:))) { return }
                app.selectAdjacentSession(by: -1)
            }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(app.sessionsByProject.isEmpty)
            Button("Collapse or Expand Project") {
                if let s = selected { app.setProject(s.project, expanded: !app.projectExpanded(s.project)) }
            }
            .disabled(selected == nil)
            Divider()
            // These were toolbar-only. Their shortcuts moved here from the
            // toolbar buttons: two views claiming one shortcut is ambiguous.
            Button("Refresh") { Task { await app.refreshNow() } }
                .keyboardShortcut("r")
            Toggle("Session Grid", isOn: Bindable(app).showGrid)
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Toggle("Show Archived", isOn: Bindable(app).showArchived)
                .keyboardShortcut("a", modifiers: [.command, .shift])
            Button("Attach") { if let s = selected { app.attach(s) } }
                .disabled(selected.map { !app.isAlive($0) || !app.canAttach || app.attachedSessions.contains($0.id) } ?? true)
            Button("Detach") { if let s = selected { app.detach(s) } }
                .keyboardShortcut("d", modifiers: [.command, .shift])
                .disabled(selected.map { !app.attachedSessions.contains($0.id) } ?? true)
            Divider()
            // ⌘F is the find shortcut everywhere, and `f` is the TUI's. The
            // search field lives in the sidebar; this puts the caret in it.
            // Hidden below macOS 15, where `.searchFocused` does not exist and
            // the item could only be a no-op — the field is still clickable.
            if #available(macOS 15, *) {
                Button("Find Session…") { app.focusSearch() }
                    .keyboardShortcut("f", modifiers: .command)
                Divider()
            }
            // ⌘R is Refresh and ⌘↩ is Attach, both already live here.
            // ⌘G was the last free one, and Review is the action most often
            // wanted while attached, where the SessionInfo button is off screen.
            Button("Review Changes") { if let s = selected { app.review(s) } }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(selected.map { !app.canReview($0) } ?? true)
            // Off unless Settings names a diff tool — an item that could only
            // report "can't find" is worse than a disabled one.
            Button("Open in Diff Tool") { if let s = selected { app.openDiffTool(s) } }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(selected.map { !app.canOpenDiffTool($0) } ?? true)
            Divider()
            Button("Edit Session…") { if !blocked, let s = selected { app.sheet = .edit(s) } }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(selected == nil)
            Button("Tags…") { if !blocked, let s = selected { app.sheet = .tags(s) } }
                .keyboardShortcut("t", modifiers: .command)
                .disabled(selected == nil)
            // No shortcut: a ⌘ key would also have to go into `paneKeybinds`
            // to survive a focused pane, and this is not an every-minute action.
            Button("Open in MergeRight") {
                if let link = selected.flatMap(app.installedMergeRightLink) { NSWorkspace.shared.open(link) }
            }
            .disabled(selected.flatMap(app.installedMergeRightLink) == nil)
            // These and Kill tmux act on a multi-selection, as the sidebar's
            // menu does; a mixed one offers the "on" half.
            let pinned = !batch.isEmpty && batch.allSatisfy(\.pinned)
            Button(pinned ? "Unpin" : "Pin to Top") { app.setPinned(batch, !pinned) }
                .disabled(batch.isEmpty)
            let protected = !batch.isEmpty && batch.allSatisfy(\.protected)
            Button(protected ? "Unprotect" : "Protect from Deletion") {
                app.setProtected(batch, !protected)
            }
            .disabled(batch.isEmpty)
            let archived = !batch.isEmpty && batch.allSatisfy(\.archived)
            Button(archived ? "Unarchive" : "Archive") { if !blocked { app.setArchived(batch, !archived) } }
            .keyboardShortcut("e", modifiers: .command)
            .disabled(batch.isEmpty)
            Divider()
            // Disabled while the core sorts by last-opened: the move would
            // succeed and the next open would undo it, which reads as a bug.
            // The TUI disables shift+↑↓ for the same reason.
            Button("Move Up") { if let s = selected { app.move(s, by: -1) } }
                .keyboardShortcut(.upArrow, modifiers: [.command, .control])
                .disabled(selected == nil || !app.canReorder)
            Button("Move Down") { if let s = selected { app.move(s, by: 1) } }
                .keyboardShortcut(.downArrow, modifiers: [.command, .control])
                .disabled(selected == nil || !app.canReorder)
            Divider()
            let alive = batch.filter(app.isAlive)
            Button("Kill tmux") { if !blocked { app.killTmux(alive) } }
                .keyboardShortcut("k", modifiers: [.command, .shift])
                .disabled(alive.isEmpty)
            // With several selected it is the batch, which skips protected ones.
            Button("Delete…") {
                if app.sheet != nil || textHasFocus(#selector(NSResponder.deleteToBeginningOfLine(_:))) { return }
                if !app.marked.isEmpty { app.askDeleteMarked() } else if let s = selected { app.askDelete(s) }
            }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(app.marked.isEmpty ? selected.map(\.protected) ?? true : app.batchCandidates.isEmpty)
            Button("Select Merged or Closed") { app.markFinished() }
                .disabled(!app.hasFinished)
        }
    }
}
