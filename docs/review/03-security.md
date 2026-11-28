# Security review (commit 3914318)

Read-only adversarial security/robustness review of the SPICE client at commit `3914318`.
Scope: trust boundaries and data flow for the `.vv` parser, Proxmox JSON→`.vv`, SpiceTransport
(TLS/CONNECT/ticket), SpiceSession endpoint + channel-list handling, clipboard and file
transfer, USB/ISO/smartcard host access, Proxmox API/token/logging, Ravada/WebKit download
helper, App Sandbox entitlements, and dependency/licensing risk. No production code or tests
were modified; no builds or live sessions were run (see "Things I could not verify").

## Executive summary

- **No Critical or High findings survived verification.** The core security invariants are
  actually implemented: the `.vv` `ca` is the sole anchor set when present, unusable
  CA/`host-subject` refuses the session, no TLS "skip verification" path exists, the NEED_SECURED
  fallback only upgrades, the ticket is memory-only and wiped, `secure-channels` is never
  silently downgraded, `.vv`/CONNECT host character sets are allow-listed, and the sandbox
  entitlements are the minimal set for the advertised features. **Overall residual risk:
  Medium**, concentrated in two places: consent/attribution at the connection hand-off
  boundary, and memory-amplification bounds against a hostile SPICE server.
- **Cheapest remaining denial-of-service is memory amplification, not a parser crash.** A single
  tiny server message can force a 64–256 MiB allocation (`COMPRESSED_DATA` LZ4, LZ4 images,
  ZLIB-GLZ, QUIC), and the only per-message cap is 128 MiB applied per channel (up to ~26
  channels per session), so a malicious server can plausibly exhaust a Mac's RAM in seconds.
- **The auto-open downloads watcher removes the last user gate for untrusted `.vv` files.** An
  opt-in feature turns "a `.vv` appeared in a folder" into an immediate, TLS-valid (attacker-CA)
  SPICE session that steals application focus, with no origin/attribution prompt. Default
  settings are safe (feature off, clipboard sharing off), but the combination is a real
  phishing/inputs-to-attacker path.
- **Several checks are inconsistent between code paths** rather than absent: the Ravada native
  broker enforces the advertised `spice-tls` driver but the WebKit download path does not;
  empty `ca=`/`host-subject=` are treated as "absent" instead of "unusable"; and the
  Proxmox API client has no redirect policy for a request that carries a powerful token.
- **Supply chain/licensing is clean in code but not in distribution.** No third-party SPM
  dependencies, no vendored C/LGPL code found, protocol constants transcribed with source
  citations; however the Homebrew cask still downloads the upstream project's binary, DMGs are
  ad-hoc signed and not notarized, and there is no third-party notices file for the BSD-derived
  `spice-protocol` material.

## Findings

### SEC-01 — Medium — Auto-open downloads watcher connects to attacker-controlled `.vv` without consent or attribution

`App/Downloads/DownloadWatcher.swift:41-53`, `App/Session/SessionWindowManager.swift:43-66`,
`App/Session/SessionWindowManager.swift:127-152`, `App/Session/SessionWindowManager.swift:192-219`.

**Scenario.** The user enables "watch folder" (default `~/Downloads`). Any `.vv` that becomes
stable in that folder is handed straight to `SessionWindowManager.open`. `openSession` only
prompts when `ConnectionProfile.plaintextExposure != .encrypted`; a crafted file with
`tls-port`, an attacker-owned `ca` and `host-subject` is "encrypted", so there is no prompt at
all. `openSession` then calls `window.makeKeyAndOrderFront` + `NSApp.activate` +
`controller.start()`: the window steals focus and the SPICE session is established to the
attacker's server. A web page can cause a download into that folder (a `.vv` with an unknown
MIME type downloads rather than renders), and any local process or AirDrop/other tool can drop
the file. The attacker then gets: a full-screen remote display the user may believe is their VM,
keystrokes typed into that window (phishing for guest credentials), and clipboard *writes* that
can be pasted later. Clipboard *reads* are limited by the existing focus gate
(`App/Session/ClipboardController.swift:117`: `allowed` requires the session window to be key),
but the focus theft makes the phishing path practical. The `delete-this-file=1` key lets the
attacker's file clean itself up.

**Fix.** Require an explicit confirmation for watcher-initiated hand-offs (filename, host, and
whether a CA pinned the server), or restrict auto-open to files generatable by the app's own
Proxmox/Ravada flows; show the connection origin in the session window (host/pinned CA
fingerprint) so a fake guest screen is distinguishable. Do not `NSApp.activate` for
non-user-initiated connections.

**Effort.** M.

### SEC-02 — Medium — 128 MiB per-message cap multiplied by ~26 channels allows multi-GiB memory exhaustion

`Packages/SpiceKit/Sources/SpiceChannels/ChannelConnection.swift:37`,
`Packages/SpiceKit/Sources/SpiceChannels/ChannelConnection.swift:119-131`,
`Packages/SpiceKit/Sources/SpiceTransport/NetworkConnector.swift:346-379`,
`Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:478-510`.

**Scenario.** The only bound on a server message is the global 128 MiB
(`ChannelConnection.maxMessageSize`). The full payload is buffered before any channel-specific
parser runs (`receiveRaw` → `NWByteStream.receive(exactly:)`, which grows an `[UInt8]` up to the
declared size). A hostile server can legitimately open 1 main + 4 display + inputs + cursor +
playback + record + smartcard + 16 usbredir channels (`maxDisplays = 4`,
`maxUSBSlots = 16`). While the bodies are in flight, each channel holds its own buffer, so a
server that sends a 128 MiB body on every channel in parallel can pin roughly 3 GiB and get the
app jetsam-killed (or swapped to death). This is a pure availability attack reachable from any
`.vv`/Proxmox/Ravada hand-off that points at a hostile server.

**Fix.** Replace the single cap with per-channel limits (main/inputs/cursor/playback/record ≈
1 MiB, smartcard ≤ `VSCMessage.maxPayload`, usbredir ≤ 4 MiB + header slack, display ≤ the
surface budget) and add a session-wide in-flight byte budget shared by the channel readers.
Reject the channel (or the session) before allocating when the header exceeds its channel's
limit.

**Effort.** S/M.

### SEC-03 — Medium — Decoders allocate output from declared wire fields, giving 64–256 MiB amplification from tiny messages

`Packages/SpiceKit/Sources/SpiceWire/Images.swift:214-217`,
`Packages/SpiceKit/Sources/SpiceChannels/ImageResolver.swift:70-73`,
`Packages/SpiceKit/Sources/SpiceCodecs/Zlib.swift:7-17`,
`Packages/SpiceKit/Sources/SpiceCodecs/LZ4ImageDecoder.swift:18-21`,
`Packages/SpiceKit/Sources/SpiceCodecs/LZ4Decoder.swift:5-10`,
`Packages/SpiceKit/Sources/SpiceChannels/USBRedirChannel.swift:134-141`,
`Packages/SpiceKit/Sources/SpiceCodecs/QUICDecoder.swift:30-41`,
`Packages/SpiceKit/Sources/SpiceCodecs/QUICDecoder.swift:175`,
`Packages/SpiceKit/Sources/SpiceCodecs/JPEGDecoder.swift:8-13`,
`Packages/SpiceKit/Sources/SpiceCodecs/JPEGDecoder.swift:33-36`.

**Scenario.** Bounds exist on *output dimensions* but the allocations happen before/while the
compressed data is validated, and the compressed inputs can be tiny:

- usbredir `COMPRESSED_DATA`: a 5-byte payload (type + `size=64 MiB` + no LZ4 data) reaches
  `LZ4Decoder.decompress`, which calls `reserveCapacity(64 MiB)` before parsing. Each of the 16
  USB slots can do this in parallel → ~1 GiB from a few hundred bytes.
- LZ4 images: descriptor `8000×8000` (allowed by `CodecLimits.maxPixels = 64 Mi`) with an empty
  LZ4 payload → `raw.reserveCapacity(256 MiB)` per display channel (4 channels).
- ZLIB-GLZ: `zlibGLZRGB.glzDataSize` is read from the wire and passed unchecked to
  `Zlib.inflate`, which allocates `expectedSize` up to 256 MiB; it is never cross-checked against
  the image descriptor or GLZ window.
- QUIC: 20 bytes of header are enough to pass `CodecLimits.check` and allocate the output
  `PixelBuffer` (up to 256 MiB).
- JPEG/MJPEG: `CGImageSourceCreateImageAtIndex` runs *before* `CodecLimits.check`; a small JPEG
  declaring huge dimensions may be decoded/allocated by ImageIO before the client rejects it
  (eager-vs-lazy ImageIO behaviour: needs verification).

A hostile server can combine these (per display channel and per USB slot) to trigger repeated
hundreds-of-MiB allocations with almost no bandwidth.

**Fix.** Validate declared sizes before allocating: cap `glzSize` against the image pixel budget
and the GLZ window; cap LZ4 `uncompressedSize` in the spicevmc path to a small multiple of
`USBTransferLimits.maxTransferLength` (4 MiB); pre-check JPEG dimensions with
`CGImageSourceCopyPropertiesAtIndex` before `CGImageSourceCreateImageAtIndex`; serialise
decoding through a session-wide decode allocation budget rather than one budget per channel.

**Effort.** M.

### SEC-04 — Medium (needs verification) — Proxmox API client has no redirect policy while carrying the API token

`Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift:64-82`,
`Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift:197-241`,
`Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift:208`,
`Packages/SpiceKit/Sources/Proxmox/ProxmoxClient.swift:276-322`.

**Scenario.** Requests are built against `https://<host>:<port>` and carry
`Authorization: PVEAPIToken=user@realm!name=<secret>`. The session delegate implements only the
TLS server-trust challenge; no `urlSession(_:task:willPerformHTTPRedirection:newRequest:...)`
handler is installed, so URLSession's default redirect policy applies (up to 20 hops, method
possibly rewritten). A compromised, misconfigured or reverse-proxied Proxmox endpoint that
answers `301/302/307/308` can move the request to another origin; whether Foundation strips
`Authorization` on a cross-origin redirect is version-dependent (see "Things I could not
verify"), but same-host redirects are certainly followed, and a 307 can replay a power-action
POST against a different path/host. Best case this fails with a confusing 401; worst case the
token leaks to a host the user never entered.

**Fix.** Implement the redirect delegate and cancel every redirect (the API has no legitimate
redirect contract), or allow same-origin `https` redirects only after re-checking
`SecTrust`/pin against the original host and dropping `Authorization` when the origin changes.
Add a response-side assertion that the effective URL's host/port equals the configured server.

**Effort.** S.

### SEC-05 — Low — Empty `ca=` / `host-subject=` are treated as "absent", silently re-enabling system trust / hostname checks

`Packages/SpiceKit/Sources/VVFile/VVFileParser.swift:188-191`,
`Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:210-226`.

**Scenario.** `if let ca = string("ca"), !ca.isEmpty` and `!subject.isEmpty` mean a `.vv` that
contains the key with an empty value behaves as if the key were missing. The documented hard
limit (AGENTS §9) is that an *unusable* `ca`/`host-subject` refuses the connection and never
falls back to system trust or hostname checks. A tampered `.vv` whose `ca`/`host-subject` was
blanked therefore produces a session that the user may believe is certificate-pinned while it
actually trusts the macOS root store (and, for `host-subject`, may fall back to a hostname check
against an opaque Proxmox host, which then fails closed). This is a fail-closed-by-accident gap,
not an authentication bypass, but it breaks the stated invariant and hides tampering.

**Fix.** Distinguish "absent" from "present but empty": if the key is present, require a usable
value or throw `.insecureConfiguration` (and surface it as "the connection file is damaged").

**Effort.** S.

### SEC-06 — Low — usbredir packet cap is 64 MiB while transfers are capped at 4 MiB, and buffering precedes the transfer check

`Packages/SpiceKit/Sources/USBRedirWire/USBRedirCodec.swift:60`,
`Packages/SpiceKit/Sources/USBRedirWire/USBRedirCodec.swift:76-92`,
`Packages/SpiceKit/Sources/SpiceChannels/USBRedirChannel.swift:486-496`,
`Packages/SpiceKit/Sources/USBRedirWire/USBRedirProtocol.swift:79-83`,
`Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:157`.

**Scenario.** `USBRedirCodec.feed` accumulates a partial packet up to `maxPacketLength`
(64 MiB) before `USBRedirChannel.reserve` applies the intended 4 MiB per-transfer cap and 32 MiB
per-slot budget. With 16 slots, a hostile server can park ~1 GiB of partial packet buffers
(plus the `body` copy while decoding) without ever completing a valid transfer. The AGENTS hard
limit says USB transfers are ≤ 4 MiB; the codec contradicts it by 16×.

**Fix.** Bound the declared packet length by the per-packet type's real maximum (bulk/interrupt/
control ≤ 4 MiB + header; control additionally ≤ 64 KiB), and enforce the per-slot outstanding
byte budget inside `feed` before appending, not after decode.

**Effort.** S.

### SEC-07 — Low — Server-controlled guest name reaches window titles unsanitised and unbounded

`Packages/SpiceKit/Sources/SpiceWire/MainMessages.swift:77-85`,
`App/Session/SessionController.swift:457-458`,
`App/Session/SecondaryDisplayWindow.swift:28`.

**Scenario.** `SPICE_MSG_MAIN_NAME` decodes up to the whole message payload (128 MiB cap) with no
length or character check; the app uses it as the session title when the `.vv` has no `title`,
and secondary display windows embed it in their titles. A hostile server can inject control
characters, bidi overrides and very large strings into the window title and accessibility labels
(UI spoofing / memory pressure). It is not a code-execution vector but breaks the documented
"server text is sanitized and truncated" rule (AGENTS §9), which is already implemented for
logged text (`ChannelLogger.sanitize`).

**Fix.** Cap `MainName` (e.g. 1 KiB), strip control/format scalars at the wire or app boundary,
and apply the same helper used for log sanitisation before assigning titles.

**Effort.** S.

### SEC-08 — Low — Ravada WebKit download path does not enforce the advertised `spice-tls` driver

`App/Ravada/RavadaPortalModel.swift:460-476`,
`App/Ravada/RavadaPortalConfiguration.swift:55-72`,
`App/Ravada/RavadaReconnectRequest.swift:117-131`.

**Scenario.** The native broker path (`RavadaDesktopStore` / `RavadaReconnectRequest`) parses the
`machine/display/<driver>/<id>.<ext>` response with `requiresTLS: display.driver == "spice-tls"`
and refuses a plain-only profile for a TLS desktop. The WebKit download path
(`readConnectionFile`) only runs `VVFileParser.parse` and forces `fullscreen = false`; the driver
parsed by `machineID(displayURL:portalURL:)` is discarded. A portal (or an XSS'd/compromised
portal) can therefore serve a plain-only `.vv` for a desktop the portal advertises as
`spice-tls`; the app degrades to the generic "connect without encryption?" prompt, which the
user can accept. That contradicts AGENTS §7e ("Any advertised TLS driver blocks fallback to
plain, even when its extension/readiness metadata is incomplete").

**Fix.** Carry the driver/fileExtension from the download URL into the read step and apply the
same `requiresTLS` guard used by `RavadaConnectionFile.profile(from:requiresTLS:)`; reject plain
profiles for `.tls.vv`/`spice-tls` downloads.

**Effort.** S.

### SEC-09 — Low — Proxmox origin is inferred from untrusted `.vv` contents, enabling a power/reconnect confused deputy

`App/Session/SessionOrigin.swift:12-15`,
`Packages/SpiceKit/Sources/Proxmox/ProxmoxModels.swift:83-91`,
`App/Session/SessionController.swift:149-166`,
`App/Proxmox/ProxmoxStore.swift:122-125`.

**Scenario.** Any `.vv` whose `host` starts `pvespiceproxy:` and whose `proxy` host matches a
saved Proxmox server becomes `.proxmox(ProxmoxVMRef)` with a caller-chosen node/vmid. The stored
API token is then used against that configured server for the file-chosen node/vmid: the Power
menu appears, automatic reconnect calls `spiceproxy` for that VM, and destructive-action
confirmations use the `.vv`-supplied `title` as the VM name (`SessionController.swift:155`), so
the dialog can name a different VM than the action targets. The token is not exfiltrated (it only
goes to the configured server) and mutations still need user clicks, but a crafted file can aim
the user's privileged session at a VM they did not choose, with a misleading confirmation label.

**Fix.** Mark references inferred from file contents as unverified (require confirmation before
power actions/reconnect, or resolve the VM name from `/cluster/resources` and display both); only
app-initiated API flows (VM list / Ravada origin) should create trusted origins.

**Effort.** M.

### SEC-10 — Low (needs verification) — Failed channel-list link can drop already-linked connections

`Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:512-555`.

**Scenario.** Channels are opened in a `withThrowingTaskGroup`; the `for try await connection in
group` loop attaches results as they arrive. If a required channel (e.g. inputs/display) fails
while other children have already produced a `ChannelConnection`, the thrown error exits the
group scope and the unconsumed results are dropped without `close()`. Those objects own
`NWByteStream`/`NWConnection` sockets (already ticket-authenticated, registered with the
synchronisation coordinator) and are not tracked by `teardown`'s arrays. With automatic
reconnect enabled by default, failed attempts may accumulate channels until the process happens
to cancel them on deallocation; whether `NWConnection` is cancelled reliably on `deinit` needs
verification.

**Fix.** Collect results explicitly (or close every received connection in a `defer`/catch),
and make `teardown` own every connection the opener ever produced.

**Effort.** S.

### SEC-11 — Low — `sendFile` sizes and opens the path from different metadata (TOCTOU / symlink)

`Packages/SpiceKit/Sources/SpiceKit/SpiceSessionFileTransfer.swift:55-58`,
`Packages/SpiceKit/Sources/SpiceKit/SpiceSessionFileTransfer.swift:82`.

**Scenario.** `url.resourceValues(isRegularFile, fileSize)` is a path-based check followed by a
second path-based `FileHandle(forReadingFrom:)`; `FileHandle` follows symlinks. If the file is
swapped between the two calls (or is a symlink the panel did not resolve), the client can send a
different object than the one the user chose, and the stale `size` truncates/aborts the
transfer. The `.vv` read path already does this correctly (`O_NOFOLLOW` + `fstat` + size/mtime/
content re-check in `SessionWindowManager.read`); the file-transfer path does not.

**Fix.** `open(O_RDONLY|O_NOFOLLOW|O_NONBLOCK)`, `fstat` for a regular-file check and size, read
from that descriptor, and re-`fstat` at the end as `DownloadScanner`/`SessionWindowManager` do
for `.vv` files.

**Effort.** S.

### SEC-12 — Low — Stale Ravada download-conversion approval can wedge all later connection downloads

`App/Ravada/RavadaPortalModel.swift:24`,
`App/Ravada/RavadaPortalModel.swift:289-300`,
`App/Ravada/RavadaPortalModel.swift:438-458`.

**Scenario.** `approveDownloadConversion` inserts an `ObjectIdentifier` into `approvedConversions`
and returns `.download`; if WebKit does not subsequently call `didBecome download` (policy race,
cancelled load, page navigating away), the entry is never consumed. `isBusy` includes
`!approvedConversions.isEmpty` and `approveDownloadConversion` refuses while the set is
non-empty, so all later `.vv` downloads are silently rejected until the user reloads/cancels the
portal page. A malicious portal page can deliberately wedge the app's connection hand-off.

**Fix.** Give approvals a short generation/deadline (cleared on navigation, view hide, or a
timer) and clear them in `didFail`/`webViewWebContentProcessDidTerminate`; log the diagnostic
category instead of silently rejecting.

**Effort.** S.

### SEC-13 — Low — No message read timeout: a server can stall a channel indefinitely after TCP keepalive succeeds

`Packages/SpiceKit/Sources/SpiceChannels/ChannelConnection.swift:91-117`,
`Packages/SpiceKit/Sources/SpiceTransport/NetworkConnector.swift:346-379`.

**Scenario.** `nextMessage`/`receive(exactly:)` have no deadline; the TCP keepalive settings
(`NetworkConnector.swift:27-34`) only detect a dead peer. A hostile or broken server can answer
keepalives while never completing a mini-header body, freezing that channel forever. If it is a
critical channel the session never fails over to the reconnect policy (the read simply never
returns); the user sees a hung window until they close it manually.

**Fix.** Add a bounded per-message/idle read timer (the link handshake already has
`ChannelOpener.linkTimeout`), and treat an idle channel exceeding it as a transport failure so
the existing reconnect/teardown logic runs.

**Effort.** S.

### SEC-14 — Low — Distribution: cask still points at the upstream project; ad-hoc, non-notarized builds

`Casks/macos-spice-client.rb:4-10`, `.github/workflows/release.yml:153-169`,
`docs/PROXMOX.md` §5, `scripts/make-dmg.sh:1-9`.

**Scenario.** The release workflow publishes a DMG to this repository and rewrites only the
cask's `version`/`sha256`, while the cask URL still targets
`github.com/pawelwiecaszek/macos-spice-client/releases/...`. Anyone following the documented
cask instructions installs a binary built by a different project (or by whoever controls that
upstream account), and the published checksum will not match. Separately, the app is ad-hoc
signed and not notarised, so the documented first-run flow teaches users to click "Open Anyway",
numbing them to Gatekeeper for this bundle. This does not weaken the runtime sandbox, but it is
a real supply-chain risk for distribution.

**Fix.** Point the cask URL at this fork's release artefacts (and fail the release workflow if
the cask host differs), then decide between Developer ID+notarisation or explicitly
"build-from-source only" instructions instead of a cask that installs unaudited bytes.

**Effort.** M (process, not code).

### SEC-15 — Low (licensing) — No third-party notices for BSD-derived protocol material; no vendored LGPL found

`LICENSE:1-3`, `Packages/SpiceKit/Sources/SpiceAgent/AgentProtocol.swift:1-5`,
`Packages/SpiceKit/Sources/SpiceChannels/DisplayChannel.swift:178`,
`Packages/SpiceKit/Sources/SpiceWire/InputsMessages.swift:15-21`.

**Scenario.** The repo is MIT-licensed and contains no `NOTICE`/`THIRD-PARTY` file. Several wire
constants/layouts are transcribed from BSD-licensed `spice-protocol` (with good inline
citations), and behaviour is cited from LGPL `spice-gtk`/`spice-common`. BSD allows this, but
redistribution should retain the upstream copyright/permission notice; without a notices file a
downstream distributor (e.g. the cask/DMG) cannot prove attribution. On the positive side, no
vendored C, binaries, or LGPL implementation code was found, and there are no third-party SPM
dependencies.

**Fix.** Add a `THIRD-PARTY-NOTICES` file listing `spice-protocol` (BSD) and any
behaviourally-referenced projects that require attribution, and make the release script package
it next to the app.

**Effort.** S.

### SEC-16 — Low — A `.vv` can silently auto-redirect newly plugged USB storage to the guest

`App/Session/USBController.swift:372-384`,
`Packages/SpiceKit/Sources/VVFile/VVFileParser.swift:205-216`,
`Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:326-356` (local filter enforcement in
`attachUSBWithLease`).

**Scenario.** `enable-usb-autoshare=1` plus a permissive `usb-filter` in a crafted `.vv` make
every newly plugged non-HID device (mass-storage sticks, phones, printers) attach to the guest
without a per-device confirmation; the filter is enforced, HID is excluded and manual attach is
confirmed, but storage devices are not. Combined with SEC-01 (a downloaded `.vv` auto-opened),
plugging in a USB drive afterwards silently exposes its contents to a remote guest. The policy
is legitimate virt-viewer behaviour, but it is file-controlled and needs no consent.

**Fix.** Require a one-time confirmation before the first automatic redirection in a session
(especially for mass-storage/human-interface classes), or restrict autoshare to devices that
match an allow-list the user created locally rather than one supplied by the `.vv`.

**Effort.** S.

### SEC-17 — Low (needs verification) — USB host capture bypasses the "in use by macOS" policy and uses a recycled registry ID

`Packages/SpiceKit/Sources/USBHost/HostUSBBackend.swift:26-45`,
`App/Session/USBController.swift:148-163`,
`App/Session/USBController.swift:233-241`.

**Scenario.** `USBController.unavailableReason` tells the user that a device `claimedByMacOS`
cannot be captured, but `HostUSBBackend.init` falls back to `.deviceSeize` after a plain open
fails; if that succeeds in a sandbox with only `com.apple.security.device.usb`, a device macOS is
using can be taken without the documented explanation. Separately, capture is bound to a
snapshot registry entry ID (`IORegistryEntryIDMatching(info.id)`) taken up to seconds earlier in
the UI; if entry IDs are recycled after an unplug/replug, the confirmation shown for one device
could apply to another. Both need hardware/IOKit verification (see "Things I could not
verify").

**Fix.** Make the UI policy and backend agree (either implement capture-with-warning or don't
attempt `.deviceSeize`), and re-validate vendor/product/serial/class from the opened device
before accepting the redirect.

**Effort.** S/M.

## Hardening quick wins

- Lower `ChannelConnection.maxMessageSize` per channel and add a session-wide in-flight byte
  budget (SEC-02); a hostile server currently gets ~26 × 128 MiB.
- Bound `zlibGLZRGB.glzDataSize` by the image pixel budget and cap spicevmc LZ4
  `uncompressedSize` near 4 MiB (SEC-03) — a one-line check each, no format change.
- Pre-check JPEG dimensions with `CGImageSourceCopyPropertiesAtIndex` before ImageIO creates the
  image (SEC-03).
- Treat present-but-empty `ca`/`host-subject` as unusable (SEC-05); add a regression test.
- Add a confirmation for watcher-initiated opens and never `NSApp.activate` for them (SEC-01).
- Cancel/reject all Proxmox API redirects (SEC-04) and assert the effective host.
- Reuse `ChannelLogger.sanitize` before assigning `MainName` to titles, and cap its length
  (SEC-07).
- Enforce the Ravada `spice-tls` driver in the WebKit download path (SEC-08) by passing the
  driver parsed in `RavadaPortalConfiguration.machineID` into `readConnectionFile`.
- Add a small per-message idle timer to `ChannelConnection` (SEC-13) to convert hangs into the
  existing reconnect path.

## Tests/fuzz cases to add

- **`.vv` fuzz:** keep extending the existing parser fuzz corpus with present-but-empty
  `ca`/`host-subject`, duplicate security keys (last-wins + warning), `proxy` with IPv6/userinfo/
  traversal, bogus `secure-channels` tokens, huge/embedded-NUL values, and a 1 MiB boundary
  file. Assert every hard limit from AGENTS §9 stays fail-closed.
- **Transport:** a real loopback CONNECT proxy test: plaintext proxy handshake, then TLS inside
  the tunnel (assert the first proxy bytes are `CONNECT …` and the next are a TLS ClientHello);
  a TLS-with-`host-subject`-only test; an unusable-CA test asserting `insecureConfiguration`; a
  `NEED_SECURED` upgrade test asserting the plain socket is closed; CONNECT response fuzz
  (non-ASCII reason, oversized headers, header split across reads).
- **Channels:** hostile mini-header fuzz for both size and per-type caps; a slow-loris server
  that sends a header and then stalls (assert timeout + reconnect); a channel-list containing
  duplicate/unknown/oversized ids and a forced failure of one required channel while others
  succeed (assert all sockets are closed).
- **Codecs:** compressed bombs: LZ4 `COMPRESSED_DATA` claiming 64 MiB with no payload; LZ4 image
  with declared 8000×8000 and empty blocks; ZLIB-GLZ with `glzDataSize` = 256 MiB; QUIC header
  with 8192×8192 and no data; a JPEG whose SOF declares huge dimensions but whose data is tiny
  (assert allocation happens only after the client dimension check).
- **Clipboard/file transfer:** pasteboard changeCount races (copy during conversion; guest DATA
  after the offer changed); guest PNG with declared 64 Mi × 64 Mi dimensions; TIFF->PNG and
  PNG-only enforcement; file-transfer symlink swap between `resourceValues` and open.
- **Ravada/WebKit:** `.vv` download for a `spice-tls` display served with only `port=` (assert
  refusal); download redirect to another origin; download whose conversion is approved but never
  becomes a `WKDownload` (assert later downloads are not wedged); stale-generation download
  finishing after navigation.
- **Proxmox:** 301/302/307 responses with and without `Location` on another host (assert no
  redirect is followed and the token is never re-sent); pinned-leaf certificate mismatch; invalid
  `ca` from the API; JSON `ca` with embedded newlines and backslashes round-trip.
- **App:** watcher auto-open with a TLS+attacker-CA `.vv` (assert confirmation/attribution is
  required); server `MAIN_NAME` with control characters and 10 MB length; `.vv` origin inference
  against a configured Proxmox server (assert power actions are labelled and confirmed with the
  server-reported VM name).

## Things I could not verify

- **No build, no tests, no live session.** Everything above is static reading plus repository
  documentation. The app/`swift test` suite was deliberately not run (no heavy builds in this
  review), so the findings are not exercised against a real server.
- **Network.framework CONNECT-then-TLS ordering — verified, not a finding.** Because TLS is
  configured in `NWParameters` while the CONNECT framer is appended to
  `defaultProtocolStack.applicationProtocols`, I built an isolated probe outside the repo
  (`/tmp`, not part of the deliverable): the proxy received `CONNECT …` in plaintext first and
  only then (after the framer's `markReady`) the TLS ClientHello. The proxy design works.
- **Whether Foundation forwards `Authorization` across Proxmox redirects** (SEC-04). Reports
  conflict by Foundation version; only a test on the deployment OS resolves it.
- **Whether `CGImageSourceCreateImageAtIndex` eagerly decodes and allocates** for a hostile
  oversized JPEG, or defers until draw (SEC-03). The fix (check properties first) is required
  either way.
- **Whether `NWConnection`/`ChannelConnection` are reliably cancelled on deallocation** when a
  channel-list link failure drops unconsumed results (SEC-10).
- **Whether `.deviceSeize` succeeds in a sandbox holding only `com.apple.security.device.usb`**
  and whether IOKit registry entry IDs are recycled quickly enough to matter (SEC-17). Needs real
  hardware.
- **Real Proxmox/Ravada server behaviour:** whether `secure-channels` emitted by current PVE
  versions ever lists names this parser rejects (`tunnel`), how ACME-only nodes populate
  `host-subject` alongside no `ca`, and whether the Ravada 2.4.6 download route always embeds
  the driver in the display URL (SEC-08).
- **Whether Safari/Finder auto-opening a downloaded `.vv` reaches the watcher without an
  additional user gesture** in the actual deployment (SEC-01); this depends on LaunchServices
  MIME handling and the user's browser settings.
- **Third-party code provenance** beyond comments/citations: I found no vendored C, binaries or
  LGPL code, but a full provenance audit of codec implementations (written from specs) was out of
  scope (SEC-15).
