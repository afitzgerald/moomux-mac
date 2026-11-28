# Mac and iPhone: what differs, and why

One engine, two apps. This is the record of every place the macOS and iPhone apps deliberately
behave differently, the reason for each, and the places they differ by accident. It replaces
`IPHONE.md`, the plan for building the phone app. The plan is done, and what survives of it is
the decisions and the measurements behind them, which are here.

**Keep it current.** A change that makes one app do something the other does not, or brings
them back into line, updates this file in the same change. Decisions are numbered so a comment
or commit message can cite one ("see docs/macos-vs-ios.md D24") without quoting it. Never
renumber. Retire a decision by striking it through and saying what replaced it.

`CLAUDE.md` owns how to build and verify either app. `docs/native-macos-rewrite.md` owns why the
Mac app has the shape it has. `docs/wire-protocol.md` in the Go repo owns the socket contract.
This file owns the *difference* between the two shells, and says so briefly where one of those
files already says it at length.

---

## The shape

The Mac app is **where you work alongside the agents**:
- a sidebar of every session
- a live pane attached to one
- a grid of all of them
- project and config management
- a keyboard shortcut for every write

The iPhone app is **how you check in on them away from the desk**:
- what an agent is asking
- what it has changed
- a way to answer it
- starting another

Read feature by feature, the phone got the features that serve checking in, and the ones that
set things up or need a large screen stayed on the Mac.

```
Sources/MoomuxKit/    one library, both platforms: wire types, client, store, layout, forms,
                      notifier, theme, attachments, link rules
Sources/Moomux/       the Mac shell   (SwiftPM executable, AppKit allowed)
Sources/MoomuxiOS/    the iPhone shell (not a SwiftPM target; swiftc or Xcode)
```

Two facts decide most of what follows:
- **Where the core is.** The Mac reaches it on the same machine over a unix socket. The phone
  reaches it across a tailnet over TCP.
- **Whether the app can start a process.** The Mac can, and runs a local `tmux attach`. iOS
  cannot, so the phone streams the pty from the core. The dividing line in the code is therefore
  AppKit plus `Process`, not "is it a view". Everything else is in the Kit.

```sh
for d in Sources/Moomux Sources/MoomuxiOS Sources/MoomuxKit; do printf '%s ' $d; fd -e swift . $d -x cat | wc -l; done
# Sources/Moomux 3980   Sources/MoomuxiOS 1953   Sources/MoomuxKit 6487   (2026-09-28)
```

---

## A. Scope

**D1. The phone ships the check-in-and-answer subset, not a small Mac app.**
- **In:** the session list in both lenses, search, the archived view, a live attached pane,
  creating a session (attachments included), rename, tags, archive, pin, protect, filing into folders (by drag
  or from detail, new folders included), folder rename/archive/delete, Kill tmux, delete (one at a time or as a batch, D59), a native
  diff, and opening files a pane names.
- **Out:** D2–D8.

**D2. No session grid on the phone.** The grid exists to see many live sessions at once, and a
6-inch screen has no "at once". The phone uses the grid's `Capture` call only as a liveness probe
(D28).

**D3. Settings, but no project management, on the phone.** The session list’s ⋯ menu opens
Settings for picker visibility, new-session defaults, usage setup and phone preferences (D47).
Projects are still managed on the Mac. With no projects at all, the list points at the Mac's
Settings → Projects, and + stays disabled.

**D4. No menu bar extra, no Dock, and no commands of its own on the phone.** A hardware keyboard
reaches the pane (the same `paneKeybinds`), but the app defines no shortcuts.

**D5. Background refresh, not push.** Real-time delivery means APNs, which means a push server,
a certificate, and a Mac that is awake to notice the transition anyway. That is out of scope by
decision. The phone polls instead, through `BGAppRefreshTask` (D48). Banners from the pocket are
late by however long iOS waits, never less than the 15 minutes asked for.

**D6. No iPad layout.** It is iPhone only: `UIDeviceFamily` 1 on the `make ios` path, and
`TARGETED_DEVICE_FAMILY = 1` in the Xcode project. Portrait and both landscapes are allowed, and
each rotation costs a reattach (D27). An iPad would mostly work as a split view, but it is not
the use case. Decide it separately if the phone app gets used.

```sh
rg -c 'TARGETED_DEVICE_FAMILY = 1' Moomux.xcodeproj/project.pbxproj                    # 2
/usr/libexec/PlistBuddy -c 'Print :UISupportedInterfaceOrientations' Resources/iOS-Info.plist
```

**D7. TestFlight, never the App Store.** An app whose purpose is driving agents on your own
computer is an App Review conversation nobody needs to have.

**D8. No notification actions, on either.** An "Approve" button would have to send keys into an
agent's pane, and there is no write path for that. A banner is already an Open button.

**D9. One repository for the Swift side.** The value is the shared Kit, and two repos would mean
versioning it as a package. The Go core is a separate repo regardless, and most of the phone's
enabling work (the tailnet listener, `Attach`, `Capture`, `Review`, `Diff`, `SaveFile`,
`ReadFile`) landed there.

---

## B. Build, targets and distribution

| | Mac | iPhone |
|---|---|---|
| Minimum OS | macOS 14 | iOS 26 |
| Local build | `swift build` + Makefile bundle (`make app`) | `swift build --triple … --product MoomuxKit`, then one `swiftc` (`make ios`) |
| Local run | `make dev` / `make run`, bundle id `app.moomux.Moomux.dev` | `make ios-run`, real bundle id, one simulator per worktree |
| Configuration | release (`make app`), debug (`make dev`, `make selfcheck`) | release on both paths |
| Signing | ad-hoc locally; Developer ID for `dist`/`notarize` | ad-hoc for the simulator; Xcode-managed for TestFlight |
| Direct download | notarized `.dmg`, stapled app and image, Homebrew cask | none |
| TestFlight | not yet | `make testflight`, run by `release.yml` after the cask |
| Bundle id | `app.moomux.Moomux` | the same |

**D10. The Kit is a static library so the phone can link it; the Mac app stays an
`executableTarget`.** `make build`, `make selfcheck` and `make dev` work as they did before the
split, with no Xcode in the loop. `type: .static` is required, not a preference: an automatic
library product cannot be named by `swift build --product`, and without that the cross-build
drags in the macOS executable and fails on `import AppKit`.

**D11. SwiftPM builds the Mac app; nothing in SwiftPM builds the iPhone app.** SwiftPM cannot
exclude a target per platform, so a plain `swift build` would try to compile UIKit views and
fail. `make ios` cross-builds the Kit and every libghostty target for the simulator, links the
shell with one `swiftc`, and assembles the bundle by hand, the same recipe as `make app`. The
Makefile comments explain both halves: `SDKROOT` is unset for `swift build` and set for `swiftc`,
and the build engine is pinned to swiftbuild.

**D12. The Xcode project exists for distribution only.** `Moomux.xcodeproj` has one iOS target,
used by `make testflight` so Xcode can make the certificate, profile and App ID from a signed-in
Apple ID. The Mac app stays out of it until it ships through TestFlight too.

**D13. One bundle identifier for both platforms.** App Store Connect carries several platforms
under one record only when they share an id, and the id is fixed at the first upload. The iOS
record must keep "Make this app available on Mac" off, since the native Mac app owns the id.

**D14. Dev builds are isolated differently on each platform, for the same reason.** Several
worktrees build at once. The Mac gives dev builds their own identifier (`.dev`) and kills only
this worktree's process. The phone cannot change identifier without leaving the TestFlight
record, so each worktree gets its own simulator (`Moomux · <worktree>`, `Scripts/sim.sh`, pruned
when the worktree goes).

**D15. The phone builds release even for the simulator.** A debug iPhone build would ship the
`assert`s that `--selftest` exists to run, so an inverted invariant would abort the app on a
phone instead of drawing. It would also leave the VT byte path at `-Onone`.

**D16. The phone ships after the Mac and cannot hold it back.** `release.yml` runs
`testflight.yml` with `needs: release`. A TestFlight build goes out only for a release Homebrew
actually got, under the same version, and a failed upload does not block the cask.

**D17. Swift 5 language mode on both SwiftPM targets.** A new target defaults to Swift 6, and
strict concurrency would break the blocking-fd socket client first.

**D53. Only the Mac checks for a newer release of itself.** `AppState.updateLoop` asks GitHub's
latest-release endpoint at launch and every six hours, and the bottom-right pill says which half
is behind ("Update available", "Core update available", or "Updates available" for both) and opens
a popover with the versions on a click. The phone updates through TestFlight, so a GitHub tag says nothing
about what it can install, and the loop is `#if os(macOS)`. The core's own update
(`Snapshot.updateAvailable`) arrives on the snapshot and is drawn by the Mac's pill; the phone
decodes it and draws nothing.

---

## C. The platform seam

**D18. Conditionals in the Kit, not a platform protocol.** Each place the Kit needs AppKit or
UIKit is an `#if` in the file that needs it:

| Site | Mac | iPhone |
|---|---|---|
| badge (`AppState.updateDockBadge`) | `NSApp.dockTile.badgeLabel` | `Notifier.setBadge` → `setBadgeCount`, only when the count moves |
| surface pool (`plainPanes`, `plainDelegates`) | present | compiled out (D26) |
| pane config (`paneConfig`) | user files + keybinds | + `phonePaneConfig` (D30) |
| system font size, font families | `NSFont`, `NSFontManager` | `UIFont`, none |
| `openDiffTool` | `ToolPath.run` | no-op |
| theme colours (`SessionTheme`) | `NSColor(name:)` dynamic provider | `UIColor { traits in … }` |
| foreground banner rule (`Notifier.report`) | none for the selected session in the active app | none for the pane on screen (`paneOnScreen`) |
| `willPresent` (`Notifier`) | not implemented: the system default | shows the banner in the foreground |
| notification tap (`Notifier`) | `NSApp.activate()`, order the window front | iOS brings the app forward itself; every tap goes through `TapRouter`, which switches to the banner's computer first (D56); the list retries until the session and its live state are in |
| What's New sheet | fixed frame | detents |
| `ToolPath` | the whole file | compiled out (`Process` is unavailable) |

```sh
rg -c '#if (os|canImport)' Sources/MoomuxKit     # AppState 7, Notifier 3, SessionTheme 3, WhatsNew 1, ToolPath 1
```

`make ios` is the portability check: one unguarded AppKit symbol in the Kit breaks the phone,
and nothing in `swift build` notices.

**D19. The libghostty runtime is one per process, and the phone is why that is enforced.**
libghostty-spm publishes no `free()`. The Mac builds one `AppState` per process from `--socket`.
The phone builds a new one per Connect. So the `TerminalController` lives in a `static`
(`AppState.runtime`), and a second store reuses it rather than stranding a `ghostty_app_t`.

---

## D. Connection

| | Mac | iPhone |
|---|---|---|
| Endpoint | unix socket, `--socket <path>` or `~/.local/share/moomux/moomux.sock` | TCP `host:port` per saved computer, in `UserDefaults`, default port 45876 (D56) |
| Auth | file permissions | the core runs `tailscale whois` on the peer |
| Connect deadline | none needed; a unix socket fails fast | 5s non-blocking connect |
| Dead peer | EOF | keepalive, ~30s to `ETIMEDOUT` |
| Switch cores | Settings → General → Core, or `--socket`; applies on relaunch (D25) | the computer's name over the list, or a pairing link (D55, D56) |
| Lifecycle hooks | none | schedules background refresh on `.background`; reconnects on leaving it (D51) |

**D20. TCP over the tailnet, with no pairing token or TLS.** WireGuard provides encryption and
machine identity, and the core authorizes each peer by `tailscale whois --json` against its own
login. The endpoint is therefore in `UserDefaults`, not the Keychain: an address is not a secret.
The core side, as built:
- **Opt-in at the machine.** `tailnet_listen = true` in `config.toml`, and it is never settable
  from the tailnet. Turning it on exposes `CreateSession`, with its userscripts and
  permission-skipping flag, to the tailnet, so that choice is made at the machine: by hand in
  `config.toml`, or by `Pair` over the unix socket — `moomux pair`, or the Mac's Settings →
  General → Core → Pair iPhone…. `Pair` checks Tailscale first, starts the listener in the
  running core (no restart), and saves the flag only once it has bound, so a failed one saves
  nothing. The core refuses `Pair` when it arrives over the tailnet listener. The value is
  readable on every snapshot as a diagnostic.
- **Bind.** The tailnet address only, never `0.0.0.0`.
- **Client pinning (phone, TCP only).** Before dialling a non-loopback address,
  `StreamSocket` requires a `utun` interface holding a `100.64.0.0/10` or
  `fd7a:115c:a1e0::/48` address and binds the socket to it (`IP_BOUND_IF`), so with Tailscale off
  nothing is sent to whatever answers a `*.ts.net` name or CGNAT address on the local network.
  Loopback dials as-is for the scratch-core bridge and the simulator. Still open: a hostile
  tailnet member's `moomux://connect` link (attack B) needs a per-pairing secret, a core change.
- **Peer cache.** Authorized peers are cached for 60s, so `tailscale` does not fork on every
  `Accept`.
- **Failure.** A failure to bind is logged and never fatal; the unix socket keeps serving.
- **`tsnet`: not used.** Making the core its own tailnet node is the more correct answer, but it
  pulls the whole `tailscale.com` module into a small `go.mod`. Reach for it if the bind proves
  fragile when the interface is down. Funnel stays off either way.

**D21. One `StreamSocket` for both families; Network.framework is not used.** The protocol is
"connect, write one line, read the answer", and `Watch` is line-delimited JSON, so an async
connection state machine is ceremony. The TCP path adds what a unix socket never needed:
- a 5s connect deadline, because a sleeping Mac parks `connect(2)` for ~75s
- keepalive at 15s idle / 5s interval / 3 probes, because a half-open link leaves `Watch` and
  `Attach` parked forever
- `SO_NOSIGPIPE`, because one keystroke after the link dies would otherwise kill the process
- `getaddrinfo`, with every answer tried, so MagicDNS names and dual-stack hosts work

Every one-shot request half-closes (`closeWrite`). A server that reads to EOF otherwise waits
forever. `Watch` and `Attach` are newline-terminated instead, because they keep writing.
*Where:* `Core/StreamSocket.swift`, `MoomuxClient.call`.

**D22. A port outside 1–65535 keeps Connect disabled.** `UInt16(clamping:)` would turn a typo
into 65535 and report "cannot connect" pointing at the wrong thing. The port is read with
`integer(forKey:)`, because a launch-argument value arrives as a string and `as? Int` silently
takes the default. *Where:* `ComputerStore`.

**D51. Leaving the background reconnects the list.** iOS suspends the app and often reclaims its
sockets while it is away, but a half-open stream says nothing until keepalive gives up, about
30s later. All that time the list showed the last snapshot and the badge said connected. So
`AppState.resume` restarts the watch stream on a fresh connection and pulls the config, which
answers at once with a whole snapshot, or with the reason the core is gone.
- **When it fires.** On *leaving* `.background`, not on reaching `.active`: a system alert
  (the notification prompt, a permission sheet) can hold the app at `.inactive` indefinitely. A
  pulled-down Notification Centre never passes through the background, so it does not reconnect.
- **Cost.** One reconnect when the old stream was healthy after all. The list is replaced only
  when the new snapshot lands, so nothing flickers. A cancelled loop exits before writing any
  state, so it cannot undo the new loop's `streaming`.
- **Measured** in the simulator: returning replaced the watch connection (a new client port, same
  app pid), and a session renamed in the store while the app was away showed its new name on
  return.

The pane's own connection has the same half-open window (D28 notices only when a read fails), so
the open pane reattaches on the same event: `RemoteAttach.resume`, from `TerminalScreen`'s
`scenePhase` handler. It checks the session survived first, and keys typed meanwhile are buffered.
*Where:* `AppState.resume`, `MoomuxiOSApp`'s `scenePhase` handler.

**D55. The phone connects from a pairing link; the Mac only draws one.** `moomux pair` and the
Mac's Pair iPhone… show a QR code for `moomux://connect?host=<tailnet IPv4>&name=<Tailscale
machine name>` (`port` optional, default 45876). The phone's connect screen scans it in-app, and
the iPhone's Camera opens it too, through the scheme the app registers. The Mac's plist does not
register it: it is the computer being paired, not a client.
- **It always asks.** An alert, "Connect to `<name>`?", with the host under it and a field holding
  the name to save it under: the code's name, or a saved computer's own rename. Leaving the code's
  name (or clearing it) saves no rename, so a rescan still refreshes it. Connect adds the
  computer, or switches to it when that address is already saved (D56), and reconnects. Cancel
  changes nothing. Tailscale vouches for the phone to the computer, not the other way round, so a link
  that silently repointed the phone would hand someone else's server every prompt, photo and
  keystroke. On a cold launch the remembered core may already be connecting; Connect stops it,
  so the link wins.
- **Tailnet hosts only, plus loopback.** `100.64.0.0/10`, `fd7a:115c:a1e0::/48` or `*.ts.net`,
  and loopback so the simulator can be tested through `Scripts/corebridge.py`. Anything else is
  refused with "This link points outside your tailnet. Enter the address manually if you meant it." A
  tailnet with a custom IP pool types the address instead. A port outside 1–65535 refuses rather
  than clamps (D22).
- **The connect screen leads with a camera.** VisionKit's `DataScannerViewController`, QR only,
  so no dependency. A scanned code takes the same path as a link opened from outside, alert
  included, but only a `moomux://connect` link gets that far: the camera reads every QR code in
  view, so anything else is ignored without a word, while one of ours that fails validation is
  refused out loud. The camera stops while an alert or sheet is up, and a code it has handed over
  is ignored until it leaves the frame, so Cancel does not bring the alert straight back. It
  neither prompts for access nor starts until launch has decided whether to reconnect: the screen
  is drawn for a frame even when a remembered core is about to replace it. Where it can't run, or
  stops mid-session, the square stays and says why instead: access denied or restricted (with a
  Settings link), or a device or simulator that can't scan, which points at the Camera app. The
  rest of the screen is one line ("Run `moomux pair` on your computer and scan the code."), an
  "Enter address manually" button and a "New to Tailscale?" link — nothing else, because the
  screen is the first thing a new user sees. The address is a sheet that starts empty and adds a
  computer named by its address (D56); the camera stops while it is up.
- **Two failures, named.** A core that hung up unread (EOF or a reset) is the tailnet listener
  turning away another Tailscale account: "`<name>` refused this iPhone. Sign in to Tailscale here
  with the same account as `<name>`." A connect that failed, timed out or did not resolve, or a
  keepalive timeout: "Can't reach `<name>`. Check that Tailscale is on, on this iPhone and on
  `<name>`, and that it's awake." Anything else is the error as before. Phone only: the Mac's
  `connection` text is unchanged.

The name is display only. It is Tailscale's, not the macOS Computer Name, so it matches the device
list on the phone and exists on Linux. The owner login stays out of the link; `pair` prints it on
the computer. *Where:* `PairingLink` (`scanned`), `ConnectFailure`, `PairingScanner`,
`MoomuxiOSApp` (`offer`, `ConnectView`), `ConnectionRow`.

**D56. The phone keeps a list of computers and is on one at a time; the Mac talks to one core.**
Scanning a new computer's code, or typing its address, adds it and switches to it; one already
saved (same host and port) is switched to, its code name refreshed. Matched on the address, not
the name: two Macs can share a hostname, and a name match would silently repoint one at the
other. The cost is that a computer whose tailnet address changed comes back as a second entry, to
Forget. The computer's name is the session list's title, and its title menu lists the saved
computers to switch between, then Manage Computers…, which opens the list — tap to switch, hold
or swipe for Rename… and Forget (confirmed). A rename survives a rescan, and
an empty one gives the code's name back. Forgetting the computer on screen moves to the first left, or
to the camera after the last. Add computer is the Connect screen with a Cancel. Disconnect is
gone from the ⋯ menu: the list does everything it was for.
- **One connection, not one per computer.** Switching is Disconnect then Connect, so nothing past
  the connect screen knows there is more than one. Seeing every computer's sessions at once would
  touch every screen and collide on session ids (`project:name` repeats across machines).
- **Every computer is watched from a pocket, none from the foreground.** Background refresh polls
  every saved computer at once, so one asleep does not use up the others' time. A store per
  other computer is kept between refreshes, and a switch leaves the one it disconnected there,
  so a computer just left can banner at once; after iOS ends the app the first refresh of each
  only seeds and sets the badge (the cold-store ceiling D48 already had). While the app is open,
  a wait on another computer says nothing until you leave it — the upgrade is a light poll of the
  others while in the foreground.
- **Banners carry their computer.** The identifier is `<computer id>|<session id>`, so the same
  session name on two computers is two banners, and once there are two computers the subtitle
  names it. A tap switches to that computer and opens the session. The phone has one notification
  delegate for the app's life (`TapRouter`), because a store per computer would each have claimed
  the delegate and the last one made would take every tap. The badge is the sum of each
  computer's count; switching away keeps that computer's share, forgetting it zeroes it.
- **The one-computer keys migrate once.** `coreHost`/`corePort`/`coreName` become the first
  entry and are removed, so forgetting every computer does not bring the old one back. The
  screenshot seam (`-coreHost`/`-corePort`) still works: it arrives in the argument domain on
  every launch and switches to that core.

*Where:* `Computers` (pure, `demo()`), `ComputerStore`, `ComputersSheet`, `MoomuxiOSApp`
(`connect`, `reconnect`, `forget`, `tapped`), `BackgroundRefresh.pollAll`, `Notifier`
(`identifier`, `tapped`, `setBadge(_:for:)`, `TapRouter`).

**D57. The phone's session list puts search and New Session at the bottom; the Mac keeps both
up top.** A phone reaches the bottom with a thumb, and the iOS 26 toolbar puts search there, so
⊕ sits beside it, as Mail and Notes do. That leaves the top bar to three things, so the computer's
name (D56) is no longer cut off: ⋯ on the left, the title in the middle, and the quota summary
alone on the right. Each agent shows its weekly quota percentage. A current 5-hour warning
or critical level switches that agent to the 5-hour percentage, labeled 5h. The phone also uses
the 5-hour figure when the weekly window is unavailable. The compact phone toolbar keeps banked
reset counts in the Usage sheet when a quota percentage is available. A wider phone toolbar
shows both when they fit. On the Mac, banked reset counts appear in the Usage popover.
Tapping the phone summary opens a Usage sheet with primary-color text and wrapping
rows. A menu renders informational text as disabled gray and truncates long token counts.
Show free quota in that sheet switches both the toolbar and the detail rows between used and free quota.
No connection icon: a healthy connection says nothing, a lost one has `ConnectionRow`,
and connecting or a write in flight (`busy`) shows as the title's subtitle, which says *what* is
slow, where a spinner only said that something was. The Mac's toolbar has the room, and its
search and ⌘N stay where a Mac app has them. This is why the phone needs iOS 26 (`.bottomBar`
search, `navigationSubtitle`, `ToolbarSpacer`). *Where:* `SessionListView`'s toolbar, `UsageMenu`.

**D59. Both apps batch-delete; the Mac picks the batch by multi-selection, the phone in a Select
mode.** The TUI's marks (space, `M`, `d`) are the model: one `AppState.marked` set, "Merged or
Closed" adds every unprotected session whose PR merged or closed (`internal/tui`'s
`markFinished`, archived ones included), and one shared `BatchDeleteSheet` lists the batch with
each session's fresh check beside it. Delete stays disabled until every check has answered, and a
check that failed reads "couldn't check", never clean. It asks once, like the single delete (the
TUI asks twice over dirty work). Protected sessions can be selected but are left out and named. On
the Mac the sidebar `List` takes a set: ⌘-click and ⇧-click, then ⌘⌫ or the row menu's "Delete N
Sessions…", and the same menu files, pins, protects, archives and kills the batch; the detail stays on the last single selection, because attaching every ⌘-clicked
session would resize each one. The phone has no ⌘-click, so ⋯ → Select Sessions puts the list in
edit mode, as Mail does, with Merged or Closed and Delete in the bottom bar. *Where:*
`AppState` (Batch delete), `BatchDeleteSheet`, `SessionList`, `SessionListView`.

---

## E. The terminal

| | Mac (`TerminalPane`) | iPhone (`TerminalScreen`) |
|---|---|---|
| Backend | `.exec`: `login … bash -c exec -l <reattach loop>` | `.inMemory`, fed by the core's `Attach` stream |
| `TERM` | `xterm-ghostty`, `TERMINFO` pointed at the bundle | `xterm-256color`, fixed core-side |
| Lifetime | pooled per session, survives selection changes | one screen, torn down when popped |
| Detach | toolbar Detach (`controller = nil`) | Back |
| Resize | live | 250ms settle, then `ResizeAttach` in place; reattach against an older core |
| Link drop | not a failure mode | "connection lost — reconnecting", 2s retry |
| Focus | taken on `viewDidMoveToWindow`, keyboard follows | taken on first arrival with the keyboard down; tap to raise it |
| Links | ⌘-click | tap, probed as ⌘-click |
| Look | the user's Ghostty config | built-in dark + phone padding |
| Size control | ⌘+ / ⌘− zoom (ghostty's own, kept in `paneKeybinds`) | Text Size in the pane's ⋯ menu, plus pinch; both saved |
| Files in | Finder drop types local shell-quoted paths | Photos/Files → `SaveFile` → pasted path |
| tmux windows | two-finger sideways swipe, ≥60pt of travel, once per gesture | one-finger sideways swipe, ≥60pt and ≥300pt/s, not from the left edge (Back) |

**D23. Different backends, same VT engine.** The Mac spawns a local `tmux attach` through
libghostty's `.exec` backend. iOS cannot spawn anything, so the pty lives on the core's machine:
the attach socket feeds `session.receive`, and the session's `write` closure sends keystrokes
back. Two of the Mac's worst bugs therefore cannot happen on the phone:
- **Shell quoting.** The Mac's `String.shellQuoted` is a security boundary. The phone builds no
  command line.
- **Terminfo.** The Mac must set `TERMINFO` for the bundle's entry. The phone's `TERM` is fixed
  core-side, because the entry has to exist on the core's machine, and `TMUX`/`TMUX_PANE` are
  stripped there so a core started inside tmux is not refused for nesting.

**D24. The attach stream has no framing, deliberately.**
1. A second connection sends one newline-terminated `Attach` line (`id`, `cols`, `rows`).
2. It gets back one `{"result":{"ok":true}}` line.
3. From then on the connection *is* the pty, and closing it is the detach.

Three consequences:
- **Errors exist only before the switch.** After `ok` there is nowhere to put one, so a failure
  *is* the socket closing.
- **The bytes behind the response line are tmux's first frame.** `AttachChannel.pending` keeps
  them. `splitLine` must tell "no newline yet" (nil) from "line complete, nothing behind it" (an
  empty remainder). A quiet session produces the second case, and conflating the two blocks
  forever. Both were measured on real traffic.
- **Size.** A missing or absurd size becomes 80x24, never 0, which looks wrong on a phone.

`Attach` runs `EnsureTmux`, so opening a parked session revives it with no separate call. A core
that can resize a live attach puts a token in that one response line (`"attach":"<token>"`), and
`ResizeAttach {attach, cols, rows}` resizes the pty in place (D27). *Where:*
`Core/AttachChannel.swift`, `MoomuxClient.resizeAttach`.

**D25. The Mac attaches locally whenever it can, and over the core's stream when it can't.**
- **Local is the cheaper path.** The pty and tmux client run on this Mac, and bytes never cross
  the socket. The terminal gets `xterm-ghostty` with its terminfo, and there's no keepalive,
  reconnect or resize debounce to get wrong. So it stays the default.
- **Choosing a core.** `--socket <path>` first. Then a core on another machine, from `coreHost`
  and `corePort` (`defaults write`, or `-coreHost` on the launch line; the names the phone used before it
  kept a list (D56), default port 45876). Then the default socket.
- **The rule (`AttachRoute`, asserted in `--selftest`).** A unix-socket core is on this machine
  by construction, so the pane attaches locally, or is unavailable with no tmux. A TCP core may
  also be this machine (its own tailnet address), so the pane attaches locally only if this
  Mac's tmux has the session (`tmux has-session`, checked once per attach, off the main actor).
  Otherwise it attaches over the core's `Attach` stream, and no local tmux is needed at all.
- **A remote pane is the phone's attach.** `RemoteAttach`, moved into the Kit, holds the settled
  first size, resize in place, reconnects that cannot revive a killed session, and keys buffered
  across a reconnect. It runs on libghostty's in-memory backend. It is pooled like a local pane,
  and `detach` closes its socket.
- **What changes with it on the Mac.**
  - A file link in the pane is fetched with `ReadFile` and opened locally.
  - A Finder drop is uploaded (D38).
  - The diff tool is off, since the worktree path names the core's disk.
  - Review, the grid, Copy Path and every write already went through the core.
- **Measured.** A core on a separate tmux server, reached over TCP. The Mac chose the remote
  route, and the client on that session was `tmux -u attach -t =moomux-macrz-1b95`, started by
  the core with `TERM=xterm-256color`, where a local attach would be `xterm-ghostty`. The pane
  drew the session's output.

Settings → General → Core sets the address (host and port), the same keys `defaults write` does,
and shows which core this window is using. It applies on relaunch, because the Mac builds one
store per process; the field is there with no core connected, since an unreachable core is when
you need it. *Where:* `AttachRoute`, `AppState.attach`, `RemoteAttach`, `SessionTerminal`,
`MoomuxApp.client()`, `CoreSection`.

**D26. Mac panes are pooled; phone panes are single-use.**
- **Mac.** `plainPanes`/`plainDelegates` keep each attached session's surface and tmux client
  alive across sidebar switches, so switching back is instant and keeps scrollback. Only Detach
  tears one down, and it has to be explicit: dropping the view does not free the surface.
- **Phone.** The stack holds at most one `TerminalScreen`. `showTerminal` truncates to an
  existing pane, or drops another session's, because each screen is its own `Attach`: a buried
  one keeps a second tmux client on the session, holding a size for a phone nobody is looking at,
  and Back would lead to a stale copy of a pane. `dismantleUIView` closes the socket.

**D27. Resizing: live on the Mac, in place on the phone.** A size change on the phone is a
`ResizeAttach` on the live connection, so tmux gets a SIGWINCH and redraws. Showing the keyboard,
hiding it and rotating no longer tear the pane down. Against a core without `ResizeAttach` (no
token on the attach, or the call refused), the phone falls back to what it always did:
- **Debounce.** The phone debounces surface sizes by 250ms. The first layout pass is measurably
  wrong: 62x62 before safe areas settle it at 62x53.
- **Resize.** It resizes (or, on an older core, reattaches) whenever the settled size changes,
  which happens on rotation and when the keyboard appears. Resizes go out on one serial queue, so
  the last size wins.
- **Disarm.** `AttachSizing.disarm` cancels the settle when a size comes back to the attached one
  inside the debounce.
- **Safe area.** The pane does not `.ignoresSafeArea(.bottom)`. The two extra rows would be drawn
  behind the home indicator, and those are the rows where tmux puts its status line and the
  cursor.

Both apps set `resizeThrottleMilliseconds: 96`. *Where:* `TerminalScreen.Coordinator`,
`AttachSizing`, and `ResizeAttach` in the core since v0.6.38 (erickgnclvs/moomux#309). Measured
against v0.6.39: a text-size change moved the phone's tmux client from 33x25 to 47x35 with the
same pid and creation time, so the connection stayed up rather than being replaced.

**D28. The phone reconnects a dropped pane.** A failed read retries every 2s. Four rules keep it
safe:
- **First attach vs later.** The first attach may revive a parked session. Every later reattach
  first asks `Capture` whether the session is alive (`Reattach.decide`), because `Attach` runs
  `EnsureTmux` and would otherwise *recreate* a killed session, agent and all. That was measured
  as "a killed session keeps re-spawning".
- **Race.** A lock-guarded `done` flag, set off the main actor before the hop to dismiss, closes
  the race in which a pending settle task revived the session.
- **Gap.** Keys typed between channels are buffered, up to 4KB, on one serial queue so they keep
  their order.
- **Reads.** `readChunk` uses `read(2)`, not `FileHandle.availableData`. The latter raises an
  Objective-C exception when a parked read's fd is closed, and that took the app down on every
  detach.

**D29. Neither device takes a session from the other.** The phone and the Mac are ordinary tmux
clients side by side. Under tmux's default `window-size latest`, the window follows whichever
client typed last, so each takes the size back on its next keystroke. The core used to run the
phone's `Attach` as `tmux attach -d`, which kicked the Mac's pane. v0.6.38 dropped `-d`
(erickgnclvs/moomux#309). Measured: a second attach left the first client in place.

The Mac pane still runs its attach inside a bash loop that offers "Press any key to reattach, or
q to close" instead of sitting on "Process exited". Something else can still detach it: a
`tmux attach -d` from another terminal, prefix-D's client chooser, or an older core. Reattaching
is manual, because whoever kicked it asked for the session. *Where:* `TerminalPane.reattachLoop`.

The tmux `window-size` option was measured before this was settled, with two clients (200x50 and
80x24) on one session under tmux 3.7c:

| `window-size` | small client types | large client types |
|---|---|---|
| `latest` (default) | window → 80x23 | window → 200x49 |
| `largest` | stays 200x49 | 200x49 |

`largest` was implemented core-side and reverted. It spares the desktop, but it charges the
phone a permanently cropped 200-column window, panned one line at a time, which puts the cost on
the client least able to absorb it. Nothing is set. What still holds:
- **The window follows the client in use.** The phone gets a properly wrapped terminal at its own
  width while it is being used. Measured: a `-x 200 -y 50` session attached from the simulator
  became 62 columns, and `tput cols` in the pane agreed.
- **A detached session keeps its size under either setting**, so the grid's snapshots of agent
  panes are unaffected.
- **`window-size` is a per-window option that a new window does not inherit.**
- **Output already printed into a shell pane stays hard-wrapped at the narrow width.** A
  full-screen agent TUI redraws on SIGWINCH and recovers completely.

**D30. Both apps draw with the user's Ghostty config; the phone adds a text size.**
- **Mac.** It reads the user's four Ghostty config files (`config`, `config.ghostty`, under XDG
  and then `com.mitchellh.ghostty`), so its panes look like their terminal. A second place to
  set the same values would conflict with those files.
- **Phone.** It has no such files, so it asks the core for them. `GhosttyConfig`
  (erickgnclvs/moomux#311) serves the same files concatenated in the same order, read on the
  core's machine, with no settings screen on the phone. On top of it the phone adds:
  - `window-padding-x = 8`, `window-padding-y = 6` and `adjust-cell-height = 14%`, appended after
    the served config (a grid drawn to the edge of a phone reads as broken, and default leading is
    too tight at arm's length). A served padding still wins where it is set, since ghostty keeps
    the last value.
  - Text Size in the pane's ⋯ menu, 8–16pt, default 11pt, plus pinch. This wins over a served
    `font-size`, since a desktop's size is not a phone's.
- **Themes on the phone.** Its resource bundle ships none, so `theme = <name>` is rewritten to
  the absolute path of the app's own copy of that vendored theme (`AppState.localizedThemes`,
  asserted in `--selftest`). A name not vendored is dropped by narrowing, as on the Mac.
  `make ios` and the Xcode target both put `Resources/ghostty-themes` in the bundle.
- **No config, or an older core.** The built-in dark palette, as before. A config that lands
  after a pane is already open rebuilds that pane once (`paneConfigGeneration`).
- **Measured** against a core built from the core's `main`, serving a scratch config with
  `theme = Dracula`, `font-size = 17` and `window-padding-x = 30`. The phone's pane drew
  Dracula's palette and the wide padding, and tmux saw 43 columns, the phone's 11pt Text Size
  rather than the served 17.

The font size is a control and not a constant because, while attached, the font decides the
session's width: 8pt gives about 62 columns and 11pt about 43, and an agent TUI hard-wraps code
below about 50. No value suits both prose and code. The size is kept across sessions and
launches, whichever way it was set: the menu or a pinch. The menu is in the pane because the pane
is where you judge it.

The package tracks pinch in a private counter, with no getter or callback, so a pinch could not
be saved. So the phone's `LinkTapView` owns pinch instead. It switches the package's recognizer
off and steps the live surface with ghostty's `increase_font_size`/`decrease_font_size`, 6–24pt.
A menu change goes through the same call, so the surface is never rebuilt; the new width reaches
the pty as an ordinary resize (D27). *Where:* `AppState.paneConfig`, `TerminalFontSize`,
`LinkTapView.setFontSize`.

**D31. Focus: the Mac raises the keyboard, the phone focuses with it down.** The Mac takes first
responder in `viewDidMoveToWindow`, because SwiftUI leaves it on the sidebar. The phone also takes
first responder once, on arrival (`didMoveToWindow`), but with the software keyboard hidden: the
key bar is an accessory view that only exists while the view is first responder, and the keyboard
would cover half the pane, where most of the value is reading what the agent is asking. A tap
raises the keyboard. Raising it shrinks the surface, which triggers a reattach (D27). Suspect that
first if input misbehaves right after the keyboard appears.

**D32. A scroll fix on the Mac only, because the phone's package grew its own.** ghostty reports
a wheel at the last pointer position and drops it when there is none. The Mac forwards
`scrollWheel` as a `mouseMoved` inside the view; delete it once libghostty-spm's AppKit view sends
a position itself. The phone used to call `sendMousePos` on `touchesBegan` for the same reason,
and stopped at libghostty-spm 2.x, whose touch scroll sends the finger's position before every
step.

**D33. The same two surface delegates on both.**
- **Clipboard confirmation.** A paste is allowed and OSC 52 is refused. With no delegate, the
  bridge silently denies the user's own multi-line paste. Both also append `clipboard-read = ask`
  after the user's (or the core-served) config: libghostty-spm completes every read as
  unconfirmed and libghostty decides from that option, so `allow` would skip the delegate.
  `clipboard-write` is left alone, because `ask` would also refuse tmux copy-mode's copies.
- **Open-URL.** Every surface installs a delegate, because without one ghostty core opens links
  itself and bypasses the allowlist.

**D52. Selecting text: in the pane on both, by pointer on the Mac and by touch on the phone.**
The Mac drags a selection in the surface and copies with ⌘C. The phone uses libghostty-spm's inline
selection, on by default since 2.0: double-tap a word, triple-tap a row, long-press for the menu,
then drag the handles and Copy. It draws its own highlight and synthesizes no mouse events, so it
works while tmux owns the mouse. A one-finger drag is still a scroll and two fingers scroll the
local grid. The app has no code for it. Until 2.0 a long-press opened our own `SelectionSheet`
over the package's viewport snapshot, an API 2.0 removed. Known limit: on a tmux pane the local
grid holds little beyond the screen, so it is the visible screen in practice. A single tap now
waits out the double-tap, which is also when `LinkTapView`'s link probe runs.

---

**D54. The phone has a key bar over its keyboard; the Mac has no keyboard to add to.** The pane's
`inputAccessoryView` is `PaneKeyBar`, not libghostty-spm's own bar: that one's items are a closed
enum and its look is four colours, so it cannot hold Moomux's buttons. The package supports a host
drawing its own (`toggleStickyModifier`, `sendKey`, `paste(text:)`), so Ctrl and Alt still ride its
sticky state. One glass pill: Ctrl, Esc, Tab; Arrow Pad, Snippets, Paste, Attach (Photos and Files);
Alt; and Hide Keyboard pinned at the right, which sends Return on a double tap instead (so a single
tap hides 0.3s late, waiting out the second). Hiding swaps the keyboard for an empty `inputView`
instead of resigning, so the bar stays docked at the bottom with the pane above it, and the same key
(now Show Keyboard) or a tap on the pane brings it back. The arrows live on a floating pad (`PaneArrowPad`) that
the bar's pad button opens over the pane — a subview of the terminal, because the accessory host
clips and hit-tests to the bar — and its keys repeat while held. A handle on its top edge drags it out of the way of an input field;
the position is kept in `UserDefaults`. The pane takes focus when it first appears, keyboard down, so
the bar is there before the first tap, and again whenever a picker or sheet over it closes. New Session
is in the toolbar's ⋯ menu and opens the same sheet without jumping to the new session (the user is
attached to another one); Changes is the toolbar's own button, always shown. Photos and Files left the
⋯ menu: the bar's paperclip is their only place on the phone.
Snippets (`Snippet`) are pasted and then sent Return as a keystroke, except one marked
not to submit (`/spawn `, which takes an argument, and `/kill`, which parks the session, so it
waits for the user's own Return). The default list carries moomux's own skills: `/spawn`, `/tag`,
`/reseed`, `/kill`. Like the first-prompt picker (D45), the menu displays and inserts skills
with the target agent's prefix. In the terminal, a bare Codex skill gets a trailing space so
one Return submits rather than only accepting Codex's completion popup. The menu's Edit
Snippets… adds, removes, reorders and edits them, and the ⏎ button per row is the submit flag;
the list lives in the phone's `UserDefaults`, not the core, so it is per device.
Paste and Snippets clear an armed Ctrl/Alt first.
Ceiling: the punctuation keys the package's bar had (`| ~ /`) are gone.

## F. Links and files

| | Mac | iPhone |
|---|---|---|
| Allowlist | `TerminalLink`: http, https, file | `WebLink`: http, https |
| Absolute path in a pane | opens locally if it exists and is viewable (image, PDF, media, text; apps, scripts, executables, folders and `.webloc` are revealed in Finder instead); in a remote pane, `ReadFile` → temp file → default app | `ReadFile` → temp file → Quick Look |
| Relative or `:line:col` path | `ResolveFile` on the core → opens locally; in a remote pane, `ReadFile` | `ReadFile` (the core resolves it) → Quick Look |
| Ticket/PR tag | `WebSheet` (in-app WKWebView) | `Link` → the claiming app, then Safari |
| Asana, Linear | rewritten to `asanadesktop://`, `linear://` | not rewritten |
| MergeRight | when on and a handler is registered | when on and `canOpenURL` (`LSApplicationQueriesSchemes`) |

**D34. Two allowlists, because a path means something different on each.** Pane output is
attacker-influenceable on both. On the Mac, a `file:` URL or a path names this disk, so it may
open. On the phone it names the core's disk, so `WebLink.filePath` sends it to `ReadFile`, and
the core decides what may be read. Quick Look needs a name it recognises, so `PreviewFile` appends
`.txt` to text files with no known type, such as `Makefile`, `.env` and `.go`.

**D35. A tap on the phone is probed as a ⌘-click.** ghostty follows a link only with ⌘ held, and
a finger carries no modifiers. On a clean tap, `LinkTapView` asks `mouse_over_link` with `super`
(plus `shift` while tmux captures the mouse), follows a link if one is there, and otherwise
toggles the keyboard as before. The Mac adds Shift to ⌘ events for the same mouse-capture reason
(`TerminalLink.addsShift`). Known limit: `link-previews = false` would stop taps finding plain
URLs.

**D36. Tags open in-app on the Mac and through the system on the phone.** On the Mac, `WebSheet`
closes with Esc and has "Open Externally" as the escape hatch. On the phone, `Link` hands an
https URL to whichever app claims it, which covers GitHub and Asana, before Safari. The Mac
rewrites Asana and Linear URLs because neither desktop app claims a universal link. The phone does not
rewrite them: the iPhone Asana app claims `app.asana.com`, so the plain https link already
reaches it. No comment in the code records that reason.

**D37. Every first-prompt attachment goes through the core, on both.** The phone has to upload,
since a phone path means nothing to an agent on the Mac. The Mac uploads too (`PromptEditor`,
`SaveFile`), so there is one path rather than two. The cost is that a dropped repo file arrives
as a copy, and folders cannot be attached. HEIC is re-encoded to JPEG, and other images the
agents cannot read to PNG (`Attachments.prepare`). Uploading is the point, not a cost to shave:
it is what makes a first prompt work against a core on another machine, which is the direction
both apps are going.

**D38. Files dropped on a *running* pane: an exception on the Mac.** A Finder drop onto a Mac pane
types local shell-quoted paths, the iTerm/Terminal convention, with no upload. The paperclip in
the phone's terminal key bar uploads the attachment and pastes the returned path with `paste(text:)`, so
bracketed paste lets claude see a file rather than typing (an image becomes `[Image #1]`). The Mac
shortcut holds only because the Mac and the core share a disk. In a remote pane (D25) the drop
is uploaded and the core's path pasted, as on the phone.

**D58. The phone has a browser for the computer's dev servers; the Mac has its own browser.**
A pane's ⋯ → Browser (`BrowserScreen`), under New Session, is a sheet holding a `WebView` whose data store sends every connection through the
core's CONNECT proxy (`ipc.TailnetProxyPort`, 45877, behind the same whois check as the IPC
port). The computer resolves and dials each name, so `localhost:3000/app` and names
from its `/etc/hosts` open unchanged, and nothing has to bind beyond loopback.
`localhost` is proxied too (measured with a logging proxy). Each session gets its own persistent
data store (`BrowserStores`), so logins survive a relaunch and stay with the session: cookies are
scoped by host, not port, so in one shared store `localhost:3000` and `localhost:3001` would
read and overwrite each other's logins. A session gone from the computer's list, deleted from any front end, takes
its store with it on the next snapshot, and forgetting the computer removes all of them. The last
URL is remembered per session too, and a link the pane's tap reports as a dev server (`BrowserAddress.isDevServer`:
a loopback name or one reserved for local use, `.localhost`/`.test`/`.local`/`.internal`) opens there rather than
in Safari, and that tap or click never reaches the program in the pane: Claude Code tracks the
mouse and would open the link itself, in the computer's browser. A swipe down closes it and puts the pane back. Plain http
needs `NSAllowsArbitraryLoadsInWebContent`, which covers web content only. The Mac needs no
browser of its own: it already reaches those servers. One address field, with no tabs and no
history beyond the last URL.

---

## G. Navigation

| | Mac | iPhone |
|---|---|---|
| Structure | `NavigationSplitView` + inspector (⌘I) | `NavigationStack` over one `Route` enum |
| Screens | detail column: grid, pane, or info | list → detail / terminal / changes / file diff |
| Modals | one root `.sheet(item: $app.sheet)` | local `@State` sheets; alerts with text fields |
| Error alert | on the root | on the `NavigationStack`, so it shows over a pushed pane |
| Search | sidebar field, ⌘F on macOS 15+ | `.searchable` on the list |
| Notification tap | selects the row, raises the window | pushes the pane (or detail, if parked) |

**D39. One route type and one destination on the phone.** Mixing `navigationDestination(for:)`
with `(isPresented:)` pushed an *empty* screen on a deep link. So did resolving the session inside
the destination closure, because that closure is not a view body and registers no observation
dependency. So each screen looks its session up in its own `body`.

**D40. Modals: one root sheet on the Mac, local state on the phone.** The Mac's Session menu can
open any form with no row on screen, so every form goes through `app.sheet`. The phone has no menu
bar. Its Rename and Tags are alerts with fields ("one field, one question"). Its "Couldn't do
that" alert hangs off the stack, because a refused Review is raised from a screen that has already
navigated to the terminal.

---

## H. The list and its rows

| | Mac (`SessionList`) | iPhone (`SessionListView`) |
|---|---|---|
| Lenses | project-first / folder-first, ⇧⌘F | the same two, ⋯ → Group by Folder |
| Project header | plain `.selectionDisabled()` row | the same |
| Row | state icon + name + badges on one line | the same |
| Quip | toolbar title for the selection | toolbar title of the attached pane |
| Font | Settings → Appearance (family, size) | system, `SidebarGrid.phoneFont` |
| Tap | select, and auto-attach if alive; double-click attaches even parked | attach if alive, else open detail |
| Empty state | "Can't reach moomux" / "No projects yet" / "No sessions" | connection row; "No sessions" only once `.connected` |

**D41. A tap never starts an agent, on either.** Selecting a Mac row auto-attaches only when the
session is alive and tmux is found. That is deliberate and works well: a selected live session
is one you want to see, and with no kicking (D29) it costs the other devices nothing. Tapping a
parked row on the phone opens detail, because `Attach` revives, and a mis-tap while scrolling
would start an agent. A tapped phone notification follows the same gate. Reviving is always a
deliberate button: Attach in detail, or double-click on the Mac.

**D42. One row line, on both.** A second line for the badges cost about half a row of height per
session on a phone and pushed three sessions off the screen. So the badges sit right-aligned on
the name's line and the name truncates at the tail, and the Mac does the same so the two lists
read alike. The quip moved to the pane's title, where it describes the session you are in.

**D43. Plain rows for headers, on both.** A Mac sidebar `Section` keeps
its own hidden disclosure state, which falls out of phase with the core's collapsed flag at
launch. The phone's `Section` has no such state, but it uses plain rows too, so a
project header can be dragged (see D44's last paragraph). Both lenses are one flat list on both.
Both lay rows out on `SidebarGrid`'s columns and rotate one chevron rather than swapping glyphs of
different widths.

**D44. Row actions follow the input device.**

| | Mac | iPhone |
|---|---|---|
| Attach | select / double-click / ⌘↩ | tap |
| Start fresh with an agent | parked detail → Attach dropdown | not exposed |
| Archive / Unarchive | ⌘E, context menu | trailing swipe, Details, pane ⋯ |
| Pin to Top / Unpin | Session menu, context menu | trailing swipe, Details, pane ⋯ |
| Details | inspector ⌘I | trailing swipe; pane ⋯ → Details |
| Review | ⌘G, context menu, detail | leading swipe, detail |
| View changes (native diff) | none (D46) | leading swipe, pane toolbar, detail |
| File into a folder | context menu → Folder, drag onto a folder header, under it or between its members | drag onto or under a folder header, from above or below, or between its members; Details or pane ⋯ → Folder |
| Rename | Edit… ⇧⌘R (with agent) | Details or pane ⋯ → Rename… (name only) |
| Tags | ⌘T, context menu | Details or pane ⋯ → Tags… |
| Delete | ⌘⌫, context menu | Details, pane ⋯ |
| Kill tmux | ⇧⌘K, context menu (not confirmed) | Details, pane ⋯ (confirmed) |
| New Folder | project header, row → Folder | Details or pane ⋯ → Folder → New Folder… |
| Diff tool, Copy Path, Move Up/Down | yes | none, deliberately |
| Reorder by drag, both lenses | drop between rows (`onMove`) | long press, drop between rows (`onMove`) |
| Reorder projects | drag a project header, or Settings → Projects chevron buttons | long press a project header, drop above or below another project |
| Ticket, Pull request, Open in MergeRight | inspector, context menu | Details, pane ⋯ |
| Folder header menu | Rename, Archive All, Unarchive All, Delete… (confirmed) | the same (long press) |

The pane's ⋯ button opens a scrollable sheet with New Session, Browser, Details, Text Size,
and the same session actions as Details.

The Mac's parked-session Attach dropdown offers **Start fresh with…**, including the current
agent. It uses the core's `StartFresh` operation to start a new conversation in the same worktree,
keeping the branch, changes, ticket and PR. Ordinary Attach resumes a conversation only when
the core can verify its identity; a refusal is shown verbatim and never triggers a fresh start.
Claude and OpenCode have preassigned identities. Codex and Antigravity bind the launched
conversation through native hooks tied to that launch's generation and workspace. Missing,
disabled or untrusted capture cannot fall back to directory history: one new entry alone is not
proof that it belongs to this session. A launch hint opens Info alongside the Mac terminal, so
Codex's instruction to trust the capture hooks in `/hooks` remains visible after attaching.
The core refuses a live session; an older core reports that an upgrade is needed, without falling
back to ordinary resume. This entry point is Mac-only for now (D44); the iPhone still offers
ordinary Attach.

The Mac row's context menu and the phone's session actions run in one order:
links; Folder, Archive, Edit/Rename, Tags; then Kill tmux and Delete. The Mac's own tools (Review,
diff tool, Copy Path, Move Up/Down) sit between the last two groups.

Kill tmux is confirmed on the phone and not on the Mac, because a phone row is a bigger target for
a mis-tap and this stops an agent mid-thought. On the phone it takes the session's pane out of the
stack first, so the pane's reconnect cannot stand the session straight back up (D28). The diff
tool needs `Process`, Move Up/Down is a keyboard task (the phone reorders by drag), and a
worktree path means nothing on a phone.

The long press on a phone row belongs to the list's `onMove` drag (no `.draggable`: an iOS `List` never delivers a drag from its own rows to a `.dropDestination`). Review moved from a context menu to a
swipe because two things on one long press means one of them never fires. Folder headers are row
content with `onTapGesture`, not a `Button`, on both, because a `Button` swallows the long press
that `.contextMenu` needs.

Project headers are rows in one flat list on both, built once by `AppState.projectFirstRows`: `onMove` carries a row only within one `ForEach`, and only a row can be dragged. So a
project is reordered by dragging its header, which lands after the last project header above the
drop (`Layout.moveProject`) and is saved as single `MoveProject` steps, since the core swaps
rather than moves for a larger delta. The same flat list is why a session dropped under another
project's header is refused. No header is `.moveDisabled` on the phone: there that also refuses a
drop at the header's index, which kept a session dragged down from ever landing in a folder.
The Mac keeps its folder headers `.moveDisabled`, and Settings' chevron buttons as well. This does
not reopen D3, since it changes only the order the core already serves.

**D45. New Session: the same form and the same single `CreateSession` call; different seeding and
exits.** Both build on `NewSessionForm` and the core's `AgentOptions`.
- **Seeding.** The Mac seeds the project from the selected row. The phone starts with no project,
  and Create waits until one is chosen, because a phone has no selection and defaulting to the
  first project put every session there unless you remembered to change it.
- **Closing.** Both close on Create and report progress through `busy`.
- **Focus after create.** Both go to the new session while `autoFocusNewSession` is on (§J):
  Settings → General on the Mac, Settings → New Sessions on the phone. It defaults to on, and each device
  keeps its own answer. The phone also requires the user to still be on the list
  (`focus: { path.isEmpty }`), because a create takes tens of seconds and a jump would detach
  whatever pane they are typing in.
  The Mac guards the same way: it jumps only if the selection is unchanged since Create and no
  pane or text view is first responder.
- **Dismissal.** The phone disables swipe-to-dismiss once anything is typed or uploading.
- **The prompt's pill.** Both apps put one row under the prompt, the same view (`PromptBar`): a
  glass pill of Attach (on the phone a menu of Photos and Files, as on the key bar; on the Mac
  straight to the file picker, since its photos are files Finder reaches) and Snippets, then one
  single-choice list of agent and model, each agent's models under its name (the button shows only
  the agent's logo; the menu's checkmark says which model), then Thinking, since the three change
  together. Neither sheet has More options or a send toggle any more (sending follows Settings'
  default); an agent with no model list (opencode) gets its free-text Model field right under
  that row. Prompt snippets are their own list
  (`Snippet.promptKey`), starting empty, appended to the prompt, with no Return flag. Both
  pickers use `/` for Claude and [Antigravity](https://antigravity.google/docs/skills/), `$` for
  Codex, and `@` for OpenCode on snippets marked as skills. Moomux's own skills opt in by default;
  Edit Snippets… has an @ button to opt any snippet in or out. The phone's pill is the key
  bar's size; the Mac's is sized to its own controls, and the Mac also takes drag and paste into
  the prompt.

---

## I. Review and diff

**D46. Review is on both; a native diff is on the phone only.**
- **Review, both apps, on its way out.** Review opens a `review` window in the session's tmux
  (the core's `Review`). On the phone, the screen then follows to the pane, because a window
  opened inside tmux means nothing unless you see it. Review needs a live session (`canReview`).
  It is expected to be phased out in favour of the native diff, so do not build on it.
- **Native diff, phone only.** At 43–62 columns the tmux pager is the worse half, so the phone
  renders the diff itself with `DiffKit`, and the core grew `Diff`: the merge-base diff as text,
  untracked files included, with no tmux needed. So `canDiff` does not need a live session, and
  a parked session's diff opens. The file list has two sections: "Uncommitted" (a file whose
  name, old or new, is in the core's `uncommitted`: it differs from `HEAD`) and "Committed on this branch ·
  against <base>". So a pushed PR with nothing local reads "No uncommitted changes", not as local
  work. The page runs in that order too. Every file is on one page, opened at the file tapped: scrolling
  runs from one file into the next, each under a header with its counts and a viewed tick, and
  the file at the top is the one the title, find and the menu act on. The stepper's Done goes back
  past the file list to wherever Changes was opened from. It is a review loop: the file stepper's Next marks a file viewed
  and goes to the next unviewed one, the list shows the marks (swipe a row to toggle one), and a
  file the agent edits again comes back unviewed (`ViewedFiles`, memory only). The ⋯ menu finds
  across the whole change (DiffKit's `DiffFind`, "3 of 12" across files) and hides
  whitespace-only edits. A markdown file can be shown rendered, before and after, Mermaid
  diagrams included (DiffKit's `PatchMarkdownPreview`). "Before" comes from the core's
  `ReadBaseFile` at the commit `Diff` answered, and "after" from `ReadFile` on the worktree.
  The same worktree read lets the unchanged lines between hunks expand (`.patchFileText`).
- **The Mac instead.** It keeps the tmux pager plus a GUI diff tool (⌘D, `ToolPath`, which does
  not exist on iOS). On a desk those beat any viewer the app could draw.

*Where:* `ChangesScreen.swift`, `AppState.loadDiff`, `AppState.review`.

---

## J. Settings and preferences

**D47. Two kinds of setting, and only one is shared.**
- **Shared (`config.toml`).** Everything in `config.toml` lives on the core, so both apps see the
  same value. The phone can edit agent and model visibility and selected new-session defaults.
- **Per device (`UserDefaults.standard`).** Everything else is in each app's own domain, and
  nothing carries it across.

```sh
rg -n 'static let \w+Key = ' Sources/MoomuxKit/App/AppState.swift     # the per-device keys
rg -n 'NSUbiquitousKeyValueStore' Sources                             # nothing: no sync
```

| Setting | Where it lives | Mac | iPhone |
|---|---|---|---|
| projects, skip-permissions, base branch, branch prefix, emoji | core | ✅ Settings → Projects | applies, not editable |
| last agent (`last_agent`) | core | written by every create, presets New Session when visible | the same |
| hidden models (`excluded_models`) | core | ✅ Settings → General → Hidden models; OpenCode models discovered across all projects on the core | ✅ Settings → Agents & Models, also from Usage |
| hidden agent types (`excluded_agents`) | core | ✅ Settings → General → Hidden agents; existing sessions can keep their agent | ✅ Settings → Agents & Models, also from Usage |
| send first prompt by default, terminal pane in new sessions | core | ✅ Settings → General | ✅ Settings → New Sessions |
| sort by last opened | core | ✅ Settings → General | applies, not editable |
| theme | core | ✅ Settings → Appearance | theme colours apply to the rows |
| project collapsed, folder collapsed | core | ✅ | ✅ (both toggle the same flag) |
| group by folder (`folderFirst`) | device | ✅ toolbar, ⇧⌘F | ✅ ⋯ menu |
| folder-subheader folding (`folderProjectCollapsed`) | device | ✅ | ✅ |
| project subheaders in folders (`showFolderProjects`) | device | ✅ Settings → Appearance | ✅ ⋯ menu |
| open PRs in MergeRight (`mergeRightLinks`) | device | ✅ Settings → General | ✅ Settings → This iPhone |
| select a new session when created (`autoFocusNewSession`) | device | ✅ Settings → General | ✅ Settings → New Sessions (D45) |
| diff tool (`diffTool`) | device | ✅ | n/a (no `Process`) |
| sidebar font (`listFontFamily`, `listFontSize`) | device | ✅ Settings → Appearance | n/a |
| sidebar on the right (`sidebarOnRight`) | device | ✅ Settings → Appearance | n/a (no side-by-side list) |
| project emoji in the list (`showProjectEmoji`) | device | ✅ Settings → Appearance | ✅ Settings → This iPhone |
| project emoji in the menu bar (`showMenuBarEmoji`) | device | ✅ Settings → Appearance | n/a (no menu bar) |
| terminal size (`terminalFontSize`) | device | n/a (D30) | ✅ pane ⋯ menu, and pinch |
| key-bar snippets (`snippets`) | device | n/a (no key bar, D54) | ✅ key bar → Edit Snippets… |
| first-prompt snippets (`promptSnippets`) | device | ✅ New Session → bolt → Edit Snippets… | ✅ New Session → bolt → Edit Snippets… |
| saved computers (`computers`; `coreHost`/`corePort` migrate once, D56) | device | n/a (`--socket`) | ✅ connect screen, the computer list |

The practical consequence: turning MergeRight links or folder grouping on at the desk does
nothing on the phone. That is harmless while each one has a control on both sides.

Both Settings screens use the project-free `OpenCodeModelCatalog` from the connected core. Saved
exclusions can be undone even if discovery doesn’t find the model or the core is too old to serve
the catalog. New Session still uses `OpenCodeOptions` for its selected project.

A project header with no emoji (none set, or `showProjectEmoji` off) drops its icon column on
both apps, so its name moves left and its sessions' dots sit under the name rather than under an
empty gap. The Mac used to keep that column empty for the `SidebarGrid` rule; it read as a stray
space.

---

## K. Notifications

| | Mac | iPhone |
|---|---|---|
| Banner when a session starts waiting | yes, except for the selected session while the app is active | yes, except for the pane on screen, in the foreground too |
| While not running | n/a: the app stays up | background refresh, at iOS's discretion, 15 minutes at the earliest |
| Count | Dock badge + menu-bar extra | app-icon badge, as fresh as the last snapshot |
| Asked | at launch (`.alert`, `.sound`, `.badge`) | the same, so the prompt covers the first screenshot on a fresh simulator |
| Tap | selects the session, raises the window | pushes the pane, or detail if parked |

**D48. Same `Notifier` and the same rule, and a background refresh to reach the pocket.**
Transition detection is shared and asserted (`Notifier.transitions`).
- **Foreground.** `willPresent` shows banners while the app is in front, which iOS otherwise
  drops. `report` leaves out the session whose pane is on screen (`AppState.paneOnScreen`), the
  phone's version of the Mac's "not for what you are looking at".
- **Background.** iOS suspends the app and holds no connection for it, so `BackgroundRefresh`
  (`MoomuxiOSApp.swift`) runs a `BGAppRefreshTask`. It is registered in `App.init`, because
  `BGTaskScheduler` silently refuses a late registration. It is scheduled when the app goes to
  the background and rescheduled first thing in each run. Each run is `AppState.pollOnce`: one
  `Watch` snapshot through the same `apply` path as the stream, so a background banner follows
  the same rules as a foreground one, and the badge moves with it.
- **Cold launch.** If iOS relaunched the app cold, there is no earlier state to compare against.
  That run only seeds and sets the badge, the same launch guard the foreground has.
- **Badge.** It is an XPC round trip, so it is sent only when the count moves.

The ceiling is D5: polling, not push. A banner can be late by however long iOS waits, and the
badge is as fresh as the last refresh it granted.

---

## L. Verification

**D49. `--selftest` covers the Kit; nothing covers `MoomuxiOS/`.** The checks run through the
shipping Mac binary, which links the Kit. So **pure logic the phone needs goes in the Kit, with a
`demo()`**. `AttachSizing`, `Reattach`, `AttachChannel.splitLine`, `WebLink`, `PreviewFile` and
`Attachments` are there for exactly this reason. SwiftUI views have no coverage on either
platform.

**D50. Screens are reached differently because input is.** The Mac has `Scripts/ui.swift`, which
walks the AX tree and refuses to drive any build but this worktree's. The simulator cannot be
driven that way, so the phone reads launch arguments from `UserDefaults`' argument domain:
`-coreHost`, `-corePort`, `-openSession <id>`, `-attach 1`, `-browser YES`, `-browserURL <url>`, `-changes YES`, `-diffFile <path>`
and `-newSession YES`. `simctl io screenshot` needs no Screen Recording grant; `make shot` does.

Traps on the phone side that are not written down anywhere else (`CLAUDE.md` has the simulator
basics):
- **`simctl launch` does not install.** Launching without `simctl install` tests the previous
  binary, so a fix and its absence both "pass". `make ios-run` installs.
- **A screenshot proves nothing about what happened after it.** Check
  `~/Library/Logs/DiagnosticReports/` for `Moomux-*.ips` after exercising a new path. That is how
  the detach crash in D28 was found.
- **`EnsureTmux` recreates a session under its canonical name** (`moomux-<name>-<hash>`), not the
  stored `tmux_session`, so `has-session` on the stored name says "gone" while the session is
  back. Diff the whole `tmux list-sessions` instead.
- **Timing the first screenshot.** At ~1.6s it beats the notification prompt but also the first
  snapshot, so every label reads "unknown". ~2.2s is the window between the two.
- **Held keys do not repeat in the simulator.** iOS sends one `pressesBegan` per hold. A device
  repeats in its HID layer, and libghostty-spm handles both paths (Lakr233/libghostty-spm#59). `TerminalDebugLog.sink`
  with `.enable(.input)` sends the package's input log to a file.
- **`NSLog` does not reach `log show` from the iOS bundle either.** Append to a file under
  `URL.temporaryDirectory` and read it through `simctl get_app_container booted app.moomux.Moomux
  data`.

---

## Shared on purpose

These look like they could differ. Here is why they do not:

- **State colours and badges** come from the core's served palette through `SessionTheme`, and
  the badge row itself is one Kit view (`SessionBadges`), so the rows agree by construction. Only
  how a tag is drawn differs: a clickable link on the Mac, a plain glyph on the phone, where the
  row's own tap attaches. The cow-and-quip title is one Kit view too (`CowQuip`); each app loads
  the mark image its own way and the phone's is the compact size.
- **Folder semantics** are Kit logic: a global namespace, `SetFolderCollapsed` everywhere, and
  loose-block vs subheader folding (`Layout`, `AppState.collapsedGroups`). Both lenses branch on
  `folder.isEmpty`. This became a rule after the phone drew the loose block and a subheader with
  one view. Both arrive as `FolderSidebarRow.project`, but they mean different things. The wrong
  version persisted a loose-block key that nothing could clear, so `collapsedGroups` now drops
  those keys, and `setFolderProject` with an empty folder forwards to `setProject`.
- **Delete asks once**, and on both the message is the safeguard (`askDelete` → `deleteWarning`).
  It says it is checking until the worktree status lands.
- **Folder Delete asks once** on both: one alert naming how many sessions, across every project,
  lose the folder (`folderDeleteWarning`).
- **Search** matches names only, over the whole store, archived sessions included, on both.
- **What's New** is one `WhatsNew` type and one baked `WhatsNew.md` per build.
- **The cow and quip title** uses the Kit's `SpeechBubble`. The phone rasterizes the Mac's SVG at
  build time rather than checking in a second asset.
- **Claude usage** (5h and weekly quota) is the snapshot's `usage`, which the core reads from
  agent-usage's file and grades itself (`level`, `stale`), drawn by the Kit's `UsageLine` on both.
  The detail is the same lines (`Usage.detail`, one per reset time) in a click-to-open popover on
  the Mac and a menu on the phone. Only the Mac's line says "used" — the phone's top bar is too
  narrow, the same call the TUI makes in its footer. No `usage` key — no agent-usage on the core's
  Mac, or an older core — draws nothing on either. The Mac's Settings → General has a "Claude
  usage" section that says why, from the snapshot's `usage_setup`, with the install command; the
  phone shows the same advice in Usage Settings, reachable from Settings even without a badge,
  or directly from the usage sheet.
- **A failed call never reads as empty.** The phone's "No sessions" waits for `.connected`, not
  merely "not down".

---

## M. Open decisions

Differences that do not hold up from the user's side, whether or not the code gives a reason for
them. A documented reason is not the same as a good experience. Settle one by promoting it to a
decision above (or changing the code), and remove it from here.

None open right now.

## N. Known drift

Not questions, just things out of step. Fix them and remove them from here.

1. **Background refresh has not been watched working.** It builds and registers, and `pollOnce`
   shares the foreground's `apply`, but a refresh only fires when iOS decides. In the simulator,
   the debugger's `_simulateLaunchForTaskWithIdentifier:` is the way to force one.
3. **The phone does not draw empty folders.** The Mac's folder-first sidebar adds a header for a
   folder nothing is filed in (`Layout.withEmptyFolders`), so it can be renamed or deleted. The
   phone's list does not, so such a folder can only be removed from the Mac.
4. **The phone does not show the core's release notes.** The Mac shows its own notes and the
   core's (`Snapshot.whatsNew`) in one What's New sheet, with separate seen versions for upgrades.
   Help → What's New shows both available histories on the Mac. The snapshot reaches the phone's
   store too, but nothing there presents the core's notes.
5. **The phone's Select mode only deletes.** On the Mac a multi-selection's row menu (and the
   Session menu) also files, pins, protects, archives and kills tmux for the whole batch
   (`AppState.targets`, the `[Session]` setters). The phone's bottom bar has Merged or Closed and
   Delete only; the same setters would serve a Select-mode menu there.
