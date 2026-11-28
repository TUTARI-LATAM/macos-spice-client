# App review (commit 3914318)

Scope: all 60 files under `App/` (~8,229 lines) plus `AppIntegrationTests/` and `App/Tests/` for coverage
claims. Read-only review; no production or test code was modified. No builds or test runs were performed
(the lead runs those). Line numbers are from `3914318`.

## Executive summary (5 bullets)

- The app layer is generally well engineered where it is testable: no force unwraps/`try!`, no obviously
  unsafe casts, long-lived task loops use `[weak self]`, and stale-result defence (generation/revision/
  receipt tokens) is unusually disciplined in clipboard, file transfer, USB/smartcard, reconnect and the
  Ravada download path. I found no provable retain cycle.
- Two high-severity defects: (1) the display view intercepts the app's own menu chords, so Settings,
  Open File, VM list, full-screen and the documented Ctrl+Alt+Del shortcut do not reach their menu items
  while the guest display has focus (and a different key is sent to the guest); (2) automatic Proxmox
  reconnect can silently accept a transport that is weaker than the original session (plaintext or fewer
  `secure-channels`), because only the Ravada reconnect path enforces the encryption-preservation rule
  that `SessionWindowManager.confirmUnencrypted` promises.
- Medium defects cluster in multi-display lifecycle (server-mode cursor missing on display channels 1–3;
  user-closed head windows retained and silently reopened; per-channel renderers/surfaces never released)
  and in error surfacing (unreadable file-transfer inputs skipped with no message; audio output failure
  logged only).
- Ravada is 21 files / 2,298 app lines plus 13 test files / 2,403 lines — 28% of `App/` — with 11 non-Ravada
  files depending on it. No repository evidence shows it is used, it does not serve the AGENTS §1
  Proxmox/`.vv` mission, and it is the largest change surface for any future core refactor. Recommend
  removal (or isolation to "portal + download", see the Ravada section).
- Test coverage is strong for extracted components and weak exactly on the primary journey: there is no UI
  test that opens a `.vv` and exercises a session window, zero tests for `Keymap`/`HotkeyMatcher`/
  `RemoteDisplayView` keyboard handling, none for `DownloadWatcher`, none for the app-side Proxmox store,
  and none for session-window stop/stale-event or head-window lifecycle.

## Findings

### A01 — High — In-session app shortcuts are swallowed by the guest display
`App/Display/RemoteDisplayView.swift:336-351`, `App/SpiceClientApp.swift:14-40`,
`App/Help/ClientHelpContent.swift:8,28`

`performKeyEquivalent` handles every Cmd chord itself unless it is one of
`{Q, W, H, Tab, Space, "?"}` (`RemoteDisplayView.swift:336`). While the display is first responder
(the normal state of a focused session), the following menu shortcuts therefore never reach the menu and
are instead encoded as guest keys: Settings `⌘,` (SpiceClientApp.swift:14-16), Open Connection File `⌘O`
(:19-20), Virtual Machines `⌘0` (:21-22), Toggle Full Screen `⌃⌘F` (:38-39) and Send Ctrl+Alt+Del
`⌃⌥⌘⌫` (:34-35). For `⌃⌥⌘⌫` this is actively wrong: `keyDown` runs, no hotkey matches
(`HotkeyMatcher.swift:24-33` binds ^⌥End, not ^⌥⌘Delete) and a bare Delete scancode is sent.
Impact: in-session Settings/File/VM navigation and full-screen shortcuts are unreachable; Help
(ClientHelpContent.swift:8 "Press ⌘, for Settings", :28 "Its menu shortcut is
Control–Option–Command–Delete") documents behaviour the app does not have; `⌘O` can open an unrelated
file picker inside the guest. Fix: add the app's own key equivalents (`,` `O` `0`, and the
Ctrl/⌘ session chords) to the reserved set, or only forward Cmd chords that the app does not declare
(`NSApp.mainMenu` check) instead of a hardcoded allow-list. Effort: S.

### A02 — High — Reconnect can silently weaken the transport
`App/Session/SessionController.swift:329-376`, `App/Session/SessionWindowManager.swift:126-219`,
`App/Ravada/RavadaReconnectRequest.swift:108-115`

`SessionWindowManager.confirmUnencrypted` documents that it asks "before every connection that would send
any channel in the clear... (reconnects in the same window don't ask again)" (:187-191, only called from
`openSession` :129). `replace` (:157-174) deliberately skips the prompt, and the Ravada branch is the only
reconnect path that re-checks encryption: `SessionController.swift:341-343` calls
`RavadaConnectionFile.preservesEncryption`. The Proxmox fresh-ticket branch (`SessionController.swift:344-345`
→ `ProxmoxStore.reconnectProfile`) and `replace` never verify that the new profile is at least as protected
as the old one. Impact: if the server (or an altered `spiceproxy` answer an operator trusts) stops offering
TLS, drops a channel from `secure-channels`, or downgrades partial→plain, automatic/manual reconnect in the
same window connects in the clear with no warning — contradicting AGENTS.md §9 ("`secure-channels` is never
downgraded") and the alert's own promise. The initial connection is warned, which makes the silent
reconnect a regression of the stated invariant. Fix: move `preservesEncryption` to a neutral helper and
apply it in `attemptReconnect` to every branch (on weakness, end the session with the
`.setUpProxmox`/`openFile`-style action or re-prompt instead of connecting). Effort: S.

### A03 — Medium — Server-mode guest cursor is never drawn on display channels 1–3
`App/Session/SessionDisplays.swift:139-175`

`showsCursorOverlay` is set only when `channel == 0` / `key.channel == 0` (`setMouseMode` :144,
cursor `.visible` :161, `applyCursor` :174). Secondary windows do exist for display channels > 0
(`handle(event, channel: id)` :42-46, `reconcile` :99-113 creates `SecondaryDisplayWindow` for every head
on those channels), so in server mouse mode (no agent / non-client-mode guest) those windows render the
guest surface with **no pointer at all**; the system cursor is only shown in client mode. The reason is
acknowledged in the comment at :173 ("The session's cursor stream currently lacks a display-channel
identity"). Impact: in a 2–4 display-channel session without vdagent the pointer is invisible on every
non-primary display. Fix: track the head/display the cursor was last positioned over (or the window under
`NSEvent.mouseLocation`) and enable the overlay per view; the current data model may require SpiceKit to
attribute cursor events to a display. Effort: M.

### A04 — Medium — A user-closed head window is retained and can silently reappear
`App/Session/SecondaryDisplayWindow.swift:48-52,74-77`, `App/Session/SessionDisplays.swift:21,87-113`

Closing a secondary head window calls `windowWillClose` → `wasClosed = true` (:74-77) but nothing tells
`SessionDisplays`: the entry stays in `windows` (:21), so the `SecondaryDisplayWindow`, its `RemoteDisplayView`
and `MetalRenderer` are retained until the next topology event, and `reconcile` only removes/recreates it
inside that event (:87-89, :101). Consequences: (a) closing a head never frees its presentation objects for
the rest of the session; (b) there is no UI path to reopen that head; (c) the next guest monitor-topology
change (including a resolution change that triggers `reconcile`) silently reopens the window the user
closed. `ClientHelpContent.swift:30` only says "Closing a head window does not disable that guest monitor",
which is true but hides the missing reopen path. Fix: have `SecondaryDisplayWindow` notify its owner on
close, remove the entry immediately, and remember the dismissed head so `reconcile` does not recreate it
until the user picks it from a "Displays" menu. Effort: M.

### A05 — Medium — Stopped controllers keep consuming session events and can arm a reconnect
`App/Session/SessionController.swift:61,190-204,231-259,272-295,418-460`

`stop()` (:190-204) never cancels or clears `tasks` (:61); it relies on `SpiceSession.teardown` finishing the
`AsyncStream`s. `handle(_:)` and `sessionEnded` have no `isStopped` guard (:418-459, :231-259). If a real
`.state(.disconnected(failure))` is already queued when the window closes (session actor failed, main actor
was busy closing), the replaced controller still runs `sessionEnded` and may call `scheduleReconnect`
(:250-255). `scheduleReconnect` does not check `isStopped`; `waitForRecoveryNetwork` (:289-295) can then park
while the Mac is offline, and the optional-chained `self` is held across that await, retaining the old
controller, its `SessionDisplays`, renderers and textures until the network returns. `attemptReconnect` does
guard `!isStopped` (:330), so nothing reconnects, but the stale task/retention window is real. Fix: guard
`:418` and `:231` with `isStopped` (or clear `tasks`/`reconnectTask` and bail in `sessionEnded`), and cancel
`tasks` in `stop()`. Effort: S.

### A06 — Medium — Unreadable/unscoped files are silently dropped on transfer
`App/Session/FileTransferController.swift:59-68`

`send(_:)` calls `startAccess`/`isReadable` and `continue`s without any error when a dropped or picked file
cannot be opened (`:65-66`); nothing is queued, nothing is shown. Directories are also accepted through the
drag-and-drop path (`RemoteDisplayView.swift:92-95` does not filter them; the open panel sets
`canChooseDirectories = false` only for its own panel, `FileTransferController.swift:50-57`). Impact: "drag
files here" appears to do nothing for permission failures and folders; no message explains why. Fix: append
the failing names to one `errorMessage` ("Could not read …") and reject directories up front. Effort: S.

### A07 — Medium — Audio output failure is log-only; no user-visible error
`App/Session/AudioController.swift:15,108-130`

When `player.start` fails, the error is only `log.error` (:123); `errorMessage` is not set and
`hasPlayback` (:15) is written in five places but read nowhere (no view or code path consumes it). The
session shows silence with no hint that audio is broken (route change, unsupported format, device
unavailable). Impact: the common "no sound" support case cannot be diagnosed from the UI. Fix: set
`errorMessage` (surfaced by `SessionView`'s existing Microphone/Files-style alerts) or show a non-modal
"Audio unavailable" badge; delete `hasPlayback` or wire it into the toolbar. Effort: S.

### A08 — Medium — Per-channel renderers and surfaces are never released
`App/Session/SessionDisplays.swift:20-21,42-46,179-183,289-296`

`sources` creates a `Source` with a fresh `MetalRenderer` lazily per display channel (:42-46) and never
prunes it when the channel stops being advertised or receives no further updates: `expectChannels` (:179-183)
only stores the set, and removal happens only in `stop()` (:296). Each `Source` can retain a full-size
`MTLTexture` (allocated in `handle(.primarySurfaceCreated)` :51-55) for the rest of the session. Given the
project's own 512 MiB surface budget (AGENTS.md §9) a 4-channel 4K session could hold dead surfaces after a
display channel closes. `SessionController` also forwards any secondary display id 1–3 regardless of
`expectedChannels` (`SessionController.swift:469-479`). Fix: on `expectChannels`/channel-destroy events,
destroy and drop sources for channels no longer present; gate `handle(_:SecondaryDisplayEvent)` on the
channel set. Effort: S.

### A09 — Medium — `MainWindowController` is a 4-feature god object with Ravada wired into the shell
`App/MainWindowController.swift:10-229`, `App/SpiceClientApp.swift:23-25`,
`App/Session/SessionController.swift:211-225,245-248,335-343`, `App/Session/SessionOrigin.swift:5-15`

One 229-line `NSWindowDelegate`/`@Observable` owns: navigation (7 pages), the WebKit portal lifecycle and
browser-data erasure (`:45-78,:193-228`), the broker desktop store and reconnect authorization
(`:80-139`), and window presentation (`:149-177`). Eleven non-Ravada files reference Ravada types, and
`SessionController` carries Ravada-only branches (`canReconnect`, `sessionEnded`, `attemptReconnect`) plus a
Ravada-only `ravadaReconnect` closure. Impact: the core shell cannot be tested without WebKit/profile state,
Ravada cannot be removed without touching every navigation path, and portal bugs and navigation bugs share
one object. Fix: extract a `PortalWindowSession` (model + store + browser-data cleanup) and a
navigation model; make `SessionController` protocol-driven for broker reconnect instead of a Ravada
closure. Effort: M (largely disappears if Ravada is removed).

### A10 — Low — Escape hatch in the portal download gate can wedge the UI as busy
`App/Ravada/RavadaPortalModel.swift:24,289-322`

`isBusy` includes `!approvedConversions.isEmpty` (:24). `approveDownloadConversion` inserts an
`ObjectIdentifier` for a `.download` policy decision (:289-293) and only `consumeDownloadConversion` inside
`begin` clears it (:295-305). If WebKit never delivers the matching `didBecome download` (policy change
aborted, element removed mid-decision), the approval stays forever and the portal renders as busy with
auto-launch blocked until the user hits Stop/Reload (`cancelCurrentAction` → `cancelDownload` clears). Fix:
give approvals a short expiry (or clear them on `didStartProvisionalNavigation`/`didFail`), or drop
`!approvedConversions.isEmpty` from `isBusy`. Effort: S.

### A11 — Low — Proxmox power/reconnect tasks outlive the closed session
`App/Session/SessionController.swift:154-165,169-188`

`power(_:)` and `startAndReconnect()` create un-cancelled `Task`s that capture `self` strongly. A shutdown on
a slow API, or the 60-iteration start-poll loop (:179-181), keeps the controller (and its windows/models)
alive after the user closed the window; `startAndReconnect` then calls `reconnectNow()`, which is filtered by
`isStopped` (:299) but only after up to a minute of API polling. Fix: store the task, cancel it in `stop()`
and check `isStopped` before `reconnectNow`. Effort: S.

### A12 — Low — Main-thread file-system polling during portal downloads
`App/Ravada/RavadaPortalModel.swift:351-367`

`monitorDownload` runs a 50 ms loop on `@MainActor` that calls `destination.resourceValues(forKeys: [.fileSizeKey])`
(a `stat` on the main thread) and reads `download.progress` for up to 30 s per connection file. Impact:
main-thread jank while the portal downloads a `.vv` (and the modal alert/reload UI is blocked behind it on
slow disks). Fix: move size checks to a `Task.detached`/actor, or use `WKDownload` progress callbacks and a
coarser (250 ms–1 s) timer. Effort: S.

### A13 — Low — Unreachable Settings scene and write-only members
`App/SpiceClientApp.swift:9-16`, `App/Input/HotkeyMatcher.swift:51-65`,
`App/Session/AudioController.swift:15`, `App/Session/SessionController.swift:45,233`,
`App/Session/SecondaryDisplayWindow.swift:8`

The `Settings { SettingsView(...) }` scene (:9-11) is unreachable because `.appSettings` is replaced by
`MainWindowController.showSettings()` (:13-16) and no `SettingsLink`/`showSettingsWindow:` exists in the
tree — a dead second settings entry point that can drift. `HotkeyMatcher.displayString` (:51-65) has no
callers; `AudioController.hasPlayback` is never read; `SessionController.isAuthenticationFailure` is set
(:233) but never read; `SecondaryDisplayWindow.display` is never read (the view's `displayID` is used
instead). Impact: dead paths increase review surface and invite drift (e.g. a future `.vv` hotkey display
feature may assume `displayString` is wired). Fix: delete them or wire them; keep a single settings
entry point. Effort: S.

### A14 — Low — Machine favorites silently vanish when a portal's address is edited
`App/Ravada/RavadaDesktopStore.swift:58-59,63-65`

The favorites UserDefaults key is `ravadaMachineFavorites.<profileUUID>.<sha256(address)>`; changing the
profile address (RavadaSettingsView saves `draft`, `RavadaPortalStore.update` keeps the profile ID) makes
the app look at a new key, so previously starred machines disappear with no message. Impact: minor data
loss for portal edits; a migration or a warning would avoid confusing "my favorites are gone". Fix: key by
profile ID (with a one-time migration that validates machine IDs against the catalog) or carry the old
defaults entry across `update`. Effort: S.

## Quick wins (≤5)

1. Reserve the app's own chords in `RemoteDisplayView.performKeyEquivalent` (`RemoteDisplayView.swift:336-351`)
   so `⌘,`, `⌘O`, `⌘0`, `⌃⌘F` and the secure-attention shortcut reach their menus; add a regression test
   that posts the events and asserts delegate output vs. menu action. (A01)
2. Hoist `RavadaConnectionFile.preservesEncryption` to a neutral helper and check it in the Proxmox/reusable
   reconnect branches before `replace`. (A02)
3. Guard `SessionController.handle`/`sessionEnded` with `isStopped` and cancel `tasks` in `stop()`. (A05)
4. Surface `errorMessage` on audio-start failure and on skipped file-transfer inputs. (A07/A06)
5. Delete the unreachable `Settings` scene and the four write-only members. (A13)

## Ravada assessment (keep / isolate / remove; concrete work)

**Decision: remove (preferred) / isolate (fallback).** Ravada is a large, security-sensitive WebKit subsystem whose value is limited to
operators of a Ravada 2.4.6 deployment, with no repo evidence that the maintainer runs one (all tests use
`portal.example.invalid`; `docs/PLAN-EQUIPO.md` has no Ravada workstream; `docs/COMPARACION-SPICE.md:188-189`
already states the Ravada portal "no aportan nada al flujo Proxmox puro"). The mission in AGENTS.md §1 is
Proxmox VE / `.vv`; a user with a Ravada portal can open it in Safari and open the downloaded `.vv` with
this app, which `App/Downloads` already automates. The one genuine delta — an embedded single-window
portal plus native desktop catalog/Start/Shutdown/Reconnect — is not worth 2,298 app lines, 2,403 test
lines, 13 test files and 11 core-file dependencies (AGENTS.md §7e is a maintenance treaty by itself).

What it costs today, concretely:
- `MainWindowController` (A09) and `SessionController` (Ravada-only branches at 211-225, 245-248, 335-343)
  carry broker-specific state machines; every navigation change must consider WebKit/download/reconnect
  state.
- Extra security surfaces for a sandboxed app: embedded WebKit navigation, JS bridge in `.defaultClient`,
  per-profile persistent WebKit stores, browser-data erasure, download approval/origin gating — each with its
  own review needs (the code is careful, but careful code still needs review).
- The primary `.vv` path is now second-class in tests: 7 of 8 UI tests are Ravada, portal/settings or Help
  flows, and the test runner launches the app with `SPICE_RAVADA_TEST_SUITE` to avoid production defaults.

**Concrete removal plan (M, ~1–2 days including test rewrite):**
1. Delete `App/Ravada/**` (21 files), `App/Session/RavadaSessionOrigin.swift`, and the Ravada cases in
   `SessionOrigin` (`SessionOrigin.swift:5-15`) and `SessionController` (`:211-225,:245-248,:335-343,:357-369`).
2. Simplify `MainWindowController` to navigation + settings/help/proxmox presentation (drop
   `model/displayedProfile/desktopStore/showPortal/showDesktops/reconnectProfile/canUseDesktopProfile/
   clearLogin/removed/updated/clearPortalIfDisplaying/eraseBrowserData`), `MainWindowView` pages, `WelcomeView`
   buttons, `SpiceClientApp` File-menu entries and the Ravada settings tab; keep `App/Downloads` (generic) and
   `App/Help` minus the Ravada topic (`ClientHelpContent.swift:10-20`); `SessionView` keeps its generic ended
   screen.
3. Delete `AppIntegrationTests/Ravada*` (13 files / 2,403 lines) and the Ravada UI tests
   (`App/Tests/SpiceClientUITests.swift:31-198`), replacing them with one `.vv`-open/session-window UI test
   covering the primary journey; keep `MainWindowNavigationTests` after trimming portal expectations.
4. Update `AGENTS.md` §7e (delete/rewrite) and `docs/COMPARACION-SPICE.md` §5, which should stop claiming a
   Ravada feature the app no longer has; adjust `SKILL`/release docs mentioning WebKit if any.
5. Verify: app builds with zero warnings, `docs/review` search for `import WebKit` returns nothing, and the
   Info.plist/entitlements need no change (WebKit needed no entitlement beyond network client).

**If removal is not acceptable**, isolate to the only defensible core: keep `RavadaPortalView/Model`
(embedded WebKit, signed-in document, cookie-preserving `.vv` download interception) and make the handed-off
session `origin: .manual`; drop the native desktop catalog, power actions, favorite store and broker
reconnect (`RavadaDesktopStore`, `RavadaDesktopPowerAction`, `RavadaDesktopListView`, `RavadaDesktopRow`,
`RavadaReconnectRequest`, `RavadaReconnectRequest`-driven `SessionController` branches and the
`RavadaCatalogCheck` diagnostics), which removes ~1,200 app lines and 3 of the 4 security surfaces while
keeping portal login. Effort M; still leaves A09 half-fixed and AGENTS §7e has to be rewritten to the
smaller contract.

## Test gaps

Ordered by primary-journey risk:

- **No test opens a `.vv` and drives a session window.** `App/Tests/SpiceClientUITests.swift` has 8 tests
  (`:18-229`): one launch smoke test, five Ravada desktop/portal flows, one portal/settings navigation test
  and one Help test; none opens a connection file or asserts a session window, toolbar, ended overlay or
  reconnect overlay. The primary user flow is only unit-tested at `SessionWindowManager.read` level
  (`ConnectionFileDeliveryTests.swift`).
- **Zero coverage for `Keymap` and `HotkeyMatcher`** (grep: no occurrences in `AppIntegrationTests/` or
  `App/Tests/`). `Keymap` carries a live `TODO(verify)` for ISO keyboards (`App/Input/Keymap.swift:14`) and
  builds the modifier-flag mapping that A01/A02 depend on. This is a pure table — cheap to test.
- **No keyboard/input tests for `RemoteDisplayView`**: `MonitorInputTests.swift` covers pointer mapping
  only; caps-lock sync, `flagsChanged` cleanup, `performKeyEquivalent`/menu interaction and stuck-key
  release (`releaseAllInput`) are untested.
- **No session-controller stale/lifecycle test**: reconnect tests (`RavadaSessionReconnectTests`) cover
  ticket cancellation and window replacement, but nothing asserts that a stopped controller ignores late
  events or arms no reconnect (A05), or that `stop()` is idempotent while stream tasks drain.
- **No `SessionDisplays` head-window test**: opening/closing/reopening secondary heads, display-channel
  cursor overlay and channel teardown (A03/A04/A08) are not exercised; `MonitorRendererTests` covers
  renderer geometry only.
- **No `DownloadWatcher` test** (only `DownloadScannerTests`): the watcher→`SessionWindowManager.open`
  hand-off with `expectedContents`, stop/restart of the polling task and security-scope release are untested.
- **No app-layer Proxmox tests**: `AppIntegrationTests` has no `ProxmoxStore`/`ProxmoxSettingsView`/
  `VMListView` coverage; only `SessionOriginTests` touches Proxmox inference. Keychain save/remove, learned
  CA persistence and `reconnectProfile` error mapping (A02's input) are unverified.
- Hosted test wiring itself is only implicit: `AppIntegrationTests` targets `SpiceClientTests` with
  `TEST_HOST` = `MacOS Spice Client.app` (`SpiceClient.xcodeproj/project.pbxproj:398-418`); one test
  (`MainWindowNavigationTests`) requires a real `NSApp`/main window, so those tests only pass in the
  hosted configuration, not under `swift test` (document this in the test plan).

## Things I could not verify

- No build, `swift test`, `xcodebuild test` or DMG run (per instructions). So: zero-warning claim,
  Swift 6 strict-concurrency diagnostics, hosted-test wiring and the UI tests are unverified; any of these
  findings could be superseded by a build failure elsewhere.
- AppKit key-equivalent dispatch order: A01 assumes the content view's `performKeyEquivalent` runs before
  the main menu for Cmd chords. That is the documented Cocoa event path (and the reason NSTextView wins
  `⌘C`), but I did not run the app to confirm a SwiftUI/AppKit session window behaves the same.
- A02's practical exposure: whether Proxmox's `spiceproxy` can return a weaker profile for a VM that was
  previously TLS/partially secured (server config change vs. only a client-side bug). The code path is
  unambiguous; the likelihood depends on deployments I cannot inspect.
- A03's fix scope: whether SpiceKit can attribute cursor events to a display/head today (the comment at
  `SessionDisplays.swift:173` says it cannot), so the fix may need a protocol/SpiceKit change rather than
  app-layer-only code.
- A10: whether WebKit guarantees a `didBecome download` callback for every `.download` policy decision; if
  it does, the wedge requires an abnormal abort and the finding is informational.
- Window replacement while full-screen (`SessionWindowManager.replace`, `:157-174`): the reconnect test
  checks frame but not full-screen state; AppKit can silently exit full-screen when
  `contentViewController` is swapped, which would be a visible regression I could not observe.
- Metal allocation limits for very large surfaces: `MetalRenderer.createSurface` trusts
  `DisplayEvent.primarySurfaceCreated` dimensions and has no allocation-failure UI; SpiceKit's bound
  (≤16384²) still allows a 1 GiB texture, but whether `makeTexture` fails gracefully on the target hardware
  was not verified.
- Real-device behaviour of the ISO/keyboard/USB paths (TODO in `Keymap.swift:14`, USB host capture limits)
  and the Ravada portal flows against a real Ravada 2.4.6 server — no server/hardware available to me.
- Entitlements/Info.plist correctness at runtime (sandbox USB/smartcard access, UTI registration for
  double-click `.vv`): plist contents were reviewed and match AGENTS §5/§9, but actual Gatekeeper/sandbox
  behaviour requires a signed run.
