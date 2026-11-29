# C5 clipboard lifetime

## Consent and ownership

Clipboard sharing is on by default for new installs and can be turned off in Settings, from the
first-launch notice or from a session's Clipboard menu. The native app offers Mac contents and
requests or writes guest contents only for an active session with sharing enabled. Stop, focus
loss and effective session-preference changes revoke queued sharing. Preference revocation is
synchronous, before asynchronous UI cleanup. A response cannot overwrite a newer local
pasteboard change.

Wire-owned agent, negotiation and guest ownership observations travel with each
delivery. A new GRAB or RELEASE retires earlier ownership before the UI consumes
that control, including while PNG conversion is suspended. Polling ownership does
not count as a new local copy or echo the guest's old clipboard back to it.

## Requests and bounded delivery

REQUEST/DATA have no request identifier. `opaque` and GRAB_SERIAL do not correlate
their replies. The client therefore permits one outstanding guest request and holds
only the latest deferred offer. New GRAB, RELEASE, timeout and capability
reannouncement do not prove that an old response has drained. An invalidated,
committed request remains a drain-only record until its matching response or actual
agent replacement. NONE and matching-type empty replies complete without replacing
the Mac clipboard. This quarantine is a conservative local policy.

A local transmission receipt distinguishes a committed request from one provably
never sent. Revoking an unsent request clears that barrier safely. Sharing and peer
state are checked again after encoding, immediately before first-chunk commitment.
Started messages retain valid framing; already committed payloads cannot be recalled.

The inbox is an unfolding stream with 16 events and 32 MiB of queued DATA by default
(finite SDK limits: 64 events/32 MiB). It never silently replaces a control message.
Overflow, malformed controls or consumer termination end clipboard delivery, retire
its observations and leave the VDI connected. Fixed diagnostic categories contain
no clipboard content. Recovery from terminal clipboard failure requires reconnect.
An unanswered committed request expires for writing after five seconds but stays
quarantined; if the peer never responds, reconnect rather than accepting an
unidentifiable late response as fresh data.

Outgoing clipboard actions are limited to 16 queued messages inside the shared
agent byte budget, including worst-case text conversion. Text line endings use
fresh peer capabilities. Failed/oversized conversion produces no-data, never a
truncated image. File, clipboard, monitor and generic agent admission use an
independently owned sender, so cancelling a feature task cannot cancel the shared
socket. Agent replacement still retires queued old-agent work.

## Session toggle, discoverability and shortcut mapping (2026-11-28)

The session toolbar has a Clipboard menu next to Files and Microphone. It reports whether the
guest agent advertises clipboard-by-demand (distinguishing a missing agent from one that does
not offer the capability), and toggles sharing **for that session only**. The General
`shareClipboard` setting is the default; the toolbar choice is a nonpersistent session override
(`ClipboardSharingPreference`) that does not write UserDefaults, does not affect other open
sessions and is carried across reconnect in `SessionCarryOver`. Once overridden, later General
changes do not touch that session. The effective General default is on for new installs, with a
persisted opt-out. Turning sharing on — from the toolbar or by a General change while the
session still follows it — revokes stale queued delivery and polls immediately, so the current
Mac clipboard is offered without waiting for the 500 ms timer; the long-lived poll remains the
fallback.

## First-launch notice (2026-11-28)

Because sharing is now on by default, a dismissible inline banner explains at launch that the
Mac clipboard is shared while a session window is active. It is never a modal: it sits above the
main window's navigation bar (and above a session's display while sharing is on), so it cannot
block the UI, a connection or a UI test. "Turn Off Clipboard Sharing" sets `shareClipboard` to
false; the dismiss button only acknowledges. The acknowledgement is persisted under
`clipboardSharingWarningAcknowledged`, so the notice does not nag on later launches. Settings ▸
General ▸ Clipboard ("Show the Clipboard Sharing Notice Again") and Help ▸ Show Clipboard
Sharing Notice call `ClipboardSharingNotice.reset()` to bring it back. Launch automation:
`SPICECLIENT_CLIPBOARD_WARNING=always|never` (or `-SPICEClientClipboardWarningAlways/Never`)
forces the choice, and XCTest runs suppress the notice unless forced on; UI tests set the
environment explicitly.

Guests paste with their own shortcut. Command is forwarded as Windows/Super by default, so ⌘V is
not Ctrl+V in Windows/Linux guests unless the editing mapping is on. The mapping is on for new
installs: plain ⌘C/⌘V/⌘X are sent as the guest's Ctrl+C/V/X (⌘V pastes in Windows/Linux; Cmd+V
only pastes in a macOS guest), and every other Command chord still goes as Windows/Super. While
the display view is first responder, ⌘C/⌘V/⌘X are never probed in the live main menu and are
never performed by the app's Edit menu: they are guest input.

The "Send ⌘C, ⌘V and ⌘X as Ctrl+C, Ctrl+V and Ctrl+X" setting is on by default, requires
Command forwarding, and maps only plain Command chords. It is read when a session starts, so
like Command forwarding it applies to new sessions. While it is on, the Command
press does **not** forward Super eagerly: a mapped chord sends only Ctrl+key, so the guest never
sees a bare Windows-key down/up pair (Start menu / desktop overview) before its paste (QA3-01).
A non-mapped Command chord lazily presses Super immediately before its key-down, and Command
release sends Super up only if it was actually pressed. Mapping-mode consequences: Command
alone and Command+click no longer forward a Super press (they are not guest chords), while all
Super shortcuts still work through the lazy press. App-menu and reserved chords keep the A01
routing (`DisplayKeyEquivalentPolicy.route`), so the mapping never fires for `.app`/`.appKit`.

Live-only checks still pending (no real guest available for this change): with the agent
running, enabling sharing from the toolbar offers text copied before the toggle and pastes
both ways while another session stays unaffected; the toolbar choice survives reconnect; with
the mapping setting on, ⌘V/⌘C/⌘X paste/copy in a Windows and a Linux guest with no Start
menu/Activities flash; with it off, ⌘C/⌘V still arrive as Super+C/Super+V; and the app's Edit
menu does not swallow ⌘C/⌘V in the Mac app.

## Images and evidence

ImageIO conversion runs off the main actor, with one conversion per controller.
Encoded data is limited to 32 MiB and decoded dimensions to 64 Mi pixels, checked
without multiplying hostile dimensions. Incoming PNG must actually be PNG. The
local TIFF fallback is re-encoded as PNG; conversion completion rechecks consent,
ownership and pasteboard freshness before writing.

Regression tests use unique named pasteboards, not the user's general clipboard.
Coverage includes text/PNG/TIFF, no-data replies, overlapping ownership, stale image
completion, preference/focus/stop, agent replacement, request receipts, byte/event
pressure, exact control layouts and cancellation-aware socket probes. The user
reported all requested live checks passed on build `66098b3`: text and image copying
in both directions, preservation of newly copied Mac text while the VDI was in the
background, and text copying after reconnect. This accepts the clipboard slice on
the tested deployment; other guest/agent combinations remain unverified.

Protocol references: [agent protocol](https://www.spice-space.org/agent-protocol.html),
[pinned agent header](https://gitlab.freedesktop.org/spice/spice-protocol/-/blob/499cc8326a672e9e5747efc017319b19e1594b42/spice/vd_agent.h),
[spice-gtk 0.42 behavior](https://gitlab.freedesktop.org/spice/spice-gtk/-/blob/f04479c16f0969fb394ebe74b6eff74e560a42f0/src/channel-main.c).
These were consulted for semantics; no upstream implementation was copied.
