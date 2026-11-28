# Core review (commit 3914318)

Scope: `SpiceWire`, `SpiceTransport`, `SpiceChannels`, `SpiceAgent`, `SpiceCodecs`
(interfaces/allocation paths only), `SpiceKit/SpiceSession.swift`, and their tests.
Read-only review; no production code or tests were modified and no build/test run was
performed. Wire constants and message layouts were cross-checked against
`spice-protocol` `protocol.h`/`enums.h` and `spice-common` `common/spice.proto`
(current master; same values as the 0.14.3 headers cited in `SpiceWire/Constants.swift`),
plus `spice-common/common/canvas_base.c` for drawing semantics.

## Executive summary (5 bullets)

- The stack is in better shape than the finding count suggests: decoding is field-by-field
  with typed `WireError`s and real bounds/offset checks, image/palette/surface budgets are
  enforced (`CodecLimits`, `DisplayChannel.maxSurfacePixels`, palette/GLZ caps), channel
  serials/barriers are tracked explicitly, and I found **no wire-format or endianness
  defects** in the layouts I sampled (link/MINI_HEADER, main init/channels/mouse mode,
  display draw/surface/stream/monitor messages, inputs, cursor, playback/record, smartcard
  VSC, agent messages).
- Two **High** items: proxied channel setup is serialized process-wide in
  `NetworkConnector`, and any cancelled caller task that is mid-write cancels the shared
  `NWConnection` (session-wide when it is the main channel).
- The per-message framing cap is **128 MiB for every channel**; a session can open up to
  26 channels, so a hostile/broken server can hold >1 GiB of transient payloads (plus
  decoder output) without tripping a budget.
- Correctness/low-lifecycle gaps remain: `SpiceSession` has no teardown on deallocation,
  no end-to-end connect deadline (a server that stalls after link leaves the window
  "connecting" forever), an unbounded user-input queue that the comment claims drops, and
  `DRAW_OPAQUE` ignores the brush the server sends and the reference canvas applies.
- Tests are strong on channels, codecs, synchronization and device lifecycles with
  in-memory servers, but the real `Network.framework` transport (TLS verify block, CONNECT
  framer, proxy slot, connect/link timeouts) has essentially no test coverage.

## Findings

### CORE-01 — High — Proxied channel setup is serialized on one process-wide slot

**File:** `Packages/SpiceKit/Sources/SpiceTransport/NetworkConnector.swift:62-83`,
`Packages/SpiceKit/Sources/SpiceTransport/NetworkConnector.swift:156-182`

**Impact:** The HTTP CONNECT target can only reach `HTTPConnectFramer.start()` through the
global `ProxyTargetSlot.shared` static, so `withTarget` is held for the entire
TCP + CONNECT + TLS setup of one channel. Every proxied channel is therefore opened
strictly one after another, process-wide, even though `SpiceSession.openChannels` starts
them concurrently (`SpiceSession.swift:515-535`, up to 26 channels). The Proxmox flow
(`proxy=` in the `.vv`) is exactly this path: session start costs N × (TCP + CONNECT +
TLS) instead of max(one handshake) over the same WAN RTT, and the serialization is
already visible in the comment at `NetworkConnector.swift:66-68`. Because Proxmox tickets
are short-lived (~30 s per `AGENTS.md`), high-RTT users can lose later channels to
`permissionDenied` while earlier ones still link. A hung proxy also blocks unrelated
sessions for up to `connectTimeout` each (15 s default).

**Fix:** Make the CONNECT target per-connection instead of process-global. Two workable
shapes: (a) attach the target to `NWProtocolFramer.Options`/`NWProtocolFramer.Message` at
`NWConnection` creation (the framer instance is per connection, so `start()` need not read
a static); or (b) key the slot by connection identity/target and release it as soon as the
framer has consumed it, so only same-target handshakes can ever touch the same slot.
If a lock must stay, it must cover only the handoff, not `stream.start`.

**Effort:** M

### CORE-02 — High — Caller-task cancellation kills the shared channel socket

**File:** `Packages/SpiceKit/Sources/SpiceTransport/NetworkConnector.swift:324-378`
(send `onCancel` at `:327-331`; receive `onCancel` at `:363-375`)

**Impact:** Both `NWByteStream.send` and `receive` install
`withTaskCancellationHandler { … } onCancel: { connection.cancel() }`. Cancelling any task
that happens to be suspended in a write therefore cancels the whole TCP/TLS connection,
not just that operation. Several public `SpiceSession` methods perform socket writes on
the caller's task: `sendMicrophone` (`SpiceSession.swift:404-407` → `RecordChannel.send`),
`insertSmartcardWithLease` (`:417-427` → `SmartcardChannel.insert` sends the ATR at
`SmartcardChannel.swift:163-169`), and `attachUSBWithLease` (`:332-356` →
`USBRedirChannel.attach` sends ep/interface/connect). The repo already treats this as an
invariant elsewhere — the agent flush path uses an owned task
(`MainChannel.swift:137-139`, `:221-227`) and `SmartcardChannel.ensureReader` comments that
"feature cancellation cannot cancel the shared channel socket"
(`SmartcardChannel.swift:263-268`) — but the public send paths do not honor it. Cancelling
a write on the **main** channel ends the whole session; on record/smartcard/usbredir it
silently kills a channel the session keeps using. In the current app most writes happen on
channel-owned tasks, so this is a latent hazard rather than an observed outage, but it is
a broken library contract for any caller that cancels work.

**Fix:** Socket writes must not participate in the caller's cancellation. Serialize writes
inside the channel (an actor-owned send queue / writer task, as `MainChannel` already
does), or drop the cancellation handler from `send` and let only `close()`/session
teardown cancel the connection. If a cancellation handler is kept for `receive`, it must
be owned by the channel's read loop, not by arbitrary callers.

**Effort:** M

### CORE-03 — Medium — 128 MiB framing cap on every channel: >1 GiB transient from one server

**File:** `Packages/SpiceKit/Sources/SpiceChannels/ChannelConnection.swift:37`,
`:119-131`; channel set at `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:488-510`

**Impact:** `maxMessageSize = 128 MiB` is applied uniformly to main, inputs, cursor,
audio, smartcard, usbredir and display channels. A session can open up to
1 main + 4 display + inputs + cursor + 16 usbredir + smartcard + playback + record = 26
channels, and each read loop can hold one payload of that size while its handler runs.
A hostile or buggy server can therefore force >1 GiB of simultaneous message payloads
before any `CodecLimits`/surface budget is involved; display decoding additionally allows
up to 64 Mi-pixel (`CodecLimits.maxPixels`, `PixelBuffer.swift:79`) buffers per image.
The current design treats this as "the configured limit" but there is no aggregate
in-flight budget and no per-channel cap.

**Fix:** Use per-channel limits (main except agent data ~4 MiB, cursor/inputs ~1 MiB,
playback/record ~128 KiB, smartcard ~128 KiB, usbredir decompressed/compressed caps
already exist) and keep 128 MiB only for display. Add a session-wide in-flight byte
budget checked in `nextMessage()`/`receiveRaw()`.

**Effort:** S

### CORE-04 — Medium — Dropping a `SpiceSession` without `disconnect()` leaves the session running

**File:** `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:100`, `:162`,
`:642-655`, `:681-718`

**Impact:** Channel read loops and event-forwarding tasks are unstructured `Task`s stored
in `tasks` and are only cancelled by `teardown()`. There is no `deinit` and no
`withTaskCancellationHandler` wrapper, so if a session is released while `.connected` or
`.connecting` (embedders, tests, or a future controller path that drops instead of
`stop()`ing) the sockets, actors and suspended `for await event` loops stay alive while the
session object is gone; `eventSink.finish()` is never called either. `SessionController`
happens to always call `stop()` → `disconnect()`, which is the only thing preventing this
today.

**Fix:** Add a `deinit` that synchronously cancels every task and finishes the sinks (the
sinks are `Sendable` continuations, so this is deinit-safe), or wrap the session in an
explicit owner type that cannot outlive teardown. Document the requirement on the public
class if deferred.

**Effort:** S

### CORE-05 — Medium — No end-to-end connect deadline after the link handshake

**File:** `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:250-278`, `:478-564`;
`Packages/SpiceKit/Sources/SpiceChannels/ChannelOpener.swift:48-64`;
`Packages/SpiceKit/Sources/SpiceChannels/MainChannel.swift:92-108`

**Impact:** `linkTimeout` only races the link/auth handshake. After the main channel links,
`connect()` waits indefinitely for `MAIN_INIT` and then `CHANNELS_LIST`; `MainChannel.run()`
is a plain `while true` read loop with no session-level timer. A server/proxy that accepts
the link and then stalls (or that never sends the channel list) leaves the window in
`.connecting` forever with no error, no reconnect classification and no user-visible
failure; the only recovery is closing the window. TCP keepalive does not help because the
peer is alive but silent.

**Fix:** Add a session connect deadline covering `connect()` → `.connected` (e.g. 30 s),
implemented as a task in `tasks` that calls `fail(.timedOut)` if the state is still
`.connecting`, cancelled once `setState(.connected)` runs. `SessionFailure` already maps
`.timedOut` to `.automatic` recovery.

**Effort:** S

### CORE-06 — Medium — User input queue is unbounded, contrary to its own documentation

**File:** `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:174`, `:284-287`,
`:633-640`

**Impact:** `send(_:)` is documented as "dropped silently if the inputs channel is not
up", but it unconditionally yields into an `.unbounded` `AsyncStream`. `forward` only
discards events once it runs, and it drops them only when `inputs == nil`. If the server
lists no inputs channel (or the inputs channel is not yet attached), every key/motion event
produced by the view is retained until teardown; a session that is connected but has no
inputs channel accumulates mouse motion for its whole lifetime. Motion events are
per-frame (up to 120/s), so this is a steady growth path.

**Fix:** Either gate `send` on a nonisolated "inputs attached" flag (set/cleared by the
actor) and drop when not ready, or use `.bufferingNewest(N)` and coalesce motion in the
queue as `InputsChannel` already does for unacknowledged motion.

**Effort:** S

### CORE-07 — Medium — `DRAW_OPAQUE` ignores the brush the server sends

**File:** `Packages/SpiceKit/Sources/SpiceChannels/DisplayChannel.swift:242-250`;
wire model at `Packages/SpiceKit/Sources/SpiceWire/DisplayMessages.swift:158-179`

**Impact:** `DrawOpaque` decodes the brush but the handler only copies the source image
with the ROP (`mutate { $0.copy(...) }`). The reference canvas
(`spice-common/common/canvas_base.c`, `canvas_draw_opaque`) blits the source into the
destination and then calls `draw_brush(..., opaque->brush, rop)`, i.e. the brush is a real
input to the opaque operation; `spice-server` marshals the brush (and pattern) for
`SPICE_MSG_DISPLAY_DRAW_OPAQUE` (`red_marshall_qxl_draw_opaque` → `fill_bits` on
`opaque.brush.u.pattern.pat`). The current code produces the source copy only (and
`applyRop`'s `.inversBrush` handling XORs the *source*, `Canvas.swift:61-72`), so opaque
draws whose result depends on the brush (pattern brushes, AND/OR/XOR ROPs) render wrong
pixels. No test or fixture in `Tests/` exercises `DRAW_OPAQUE`; the drawing docs only
discuss ROP3/stroke/text.

**Fix:** Mirror the reference canvas: draw source into the clipped/masked region, then
apply the brush over the same region with the ROP (reuse the pattern/solid fill path with
the region as the destination). Add a small golden test with a solid brush and an AND/OR
ROP plus a pattern brush case.

**Effort:** M

### CORE-08 — Medium — Cursor cache bounded by entry count only: up to 256 MiB

**File:** `Packages/SpiceKit/Sources/SpiceChannels/CursorChannel.swift:28-30`,
`:83-94`

**Impact:** `maxCacheEntries = 256` with `maxCursorSize = 512` allows
256 × 512 × 512 × 4 B = **256 MiB** of retained cursor images from a server that sends
distinct `CACHE_ME` 512×512 cursors; the cache is cleared only when the 257th entry
arrives. This is not a crash, but it is the largest un-budgeted server-controlled
allocation in the channel layer and it is absent from the hard-limit list in `AGENTS.md`
(which caps palettes, surfaces, streams and clipboard). Each non-cached cursor also
allocates and drops its pixels, so a `CACHE_ME` flood causes repeated multi-hundred-KiB
allocations.

**Fix:** Add a byte budget (e.g. 16 MiB, matching the spirit of the palette cap) and evict
oldest/clear on overflow; also cap `unique` churn. One `Int` counter alongside
`cache`, no protocol change.

**Effort:** S

### CORE-09 — Low — Completed channels are neither attached nor closed when a sibling fails

**File:** `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:515-559`

**Impact:** `for try await connection in group` stops consuming as soon as a failing child
throws; successful results already produced by siblings are discarded without `close()`.
The group's result storage releases them, but nothing cancels the underlying
`NWConnection`/actor explicitly, and `teardown()` later only closes the channels that were
attached (`spice:692-705`). On a startup failure this can leave already-linked channels
alive until ARC releases them (and the server keeps them linked meanwhile), which makes
shutdown/leak analysis non-deterministic.

**Fix:** Consume results in a `while let connection = try? await group.next()`-style loop
and explicitly `await connection.close()` for anything not attached (or catch around the
iteration, drain remaining results, close them, then rethrow). Attaching inside the child
task would also work but changes actor ordering.

**Effort:** S

### CORE-10 — Low — `secure-channels` translation is fail-open for unmapped channel names

**File:** `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:227-235`

**Impact:** `profile.secureChannels == .some(names)` is translated with
`Set(names.compactMap { name in ChannelType.allCases.first { $0.description == name.rawValue } })`.
Names that cannot be mapped are silently dropped. The `.vv` parser currently rejects
unknown names and the two enums are in sync (`ChannelName` vs `ChannelType`), so this is
latent; but the security stance in `AGENTS.md` and in `endpoint(for:)` is to *refuse*
settings that cannot be honoured, and a future channel name added to `ConnectionProfile`
but not to `ChannelType` would silently downgrade that channel to plaintext when both
ports are offered (the `.some` route at `SpiceEndpoint.swift:76-82`).

**Fix:** Build the mapping with an exhaustive `switch ChannelName` (or throw
`.insecureConfiguration` when any name is unmapped) so it fails closed and the compiler
forces future channels to be handled.

**Effort:** S

### CORE-11 — Low — ZLIB_GLZ allocates up to 256 MiB from a 12-byte image header

**File:** `Packages/SpiceKit/Sources/SpiceCodecs/Zlib.swift:7-18`; caller
`Packages/SpiceKit/Sources/SpiceChannels/ImageResolver.swift:70-72`

**Impact:** `glzSize` in `SpiceZlibGlzRGBData` is an unvalidated `uint32`; `Zlib.inflate`
accepts up to 256 MiB and immediately allocates `[UInt8](repeating: 0, count: expectedSize)`
before attempting inflate and comparing the written size. A 12-byte image message with a
forged `glz_data_size` therefore forces a 256 MiB zeroed allocation (repeatedly, with
multiple images) even though the compressed body cannot produce that output. The eventual
`written == expectedSize` check throws, but the transient allocation already happened.

**Fix:** Bound `expectedSize` against the GLZ header that follows (GLZ carries
width/height/stride in its 33-byte header: `GLZDecoder` already validates ≤64 Mi-pixels),
or stream-inflate into a buffer that grows toward the declared size instead of
preallocating it.

**Effort:** M

### CORE-12 — Low — `ChannelsList` count is not bounded before allocation/iteration

**File:** `Packages/SpiceKit/Sources/SpiceWire/MainMessages.swift:43-51`

**Impact:** Only `Int(count) * 2 <= remaining` is checked. A 128 MiB channel-list message
(i.e. the `ChannelConnection.maxMessageSize` cap) can declare ~64 M entries, causing a
~128 MiB `[Entry]` and a 64 M-iteration loop on the main read loop. The session later
deduplicates and caps what it opens (`SpiceSession.swift:486-510`), but the parse cost and
allocation amplification (~2× message size) happen first.

**Fix:** Reject `count > 256` (the protocol lists one entry per channel; 256 is already
generous) before `reserveCapacity`, consistent with `WaitForChannels`/`MonitorsConfig`
style hard limits.

**Effort:** S

### CORE-13 — Low — `AGENT_DATA` payloads are buffered before the agent-size check

**File:** `Packages/SpiceKit/Sources/SpiceAgent/AgentProtocol.swift:116-147`; caller
`Packages/SpiceKit/Sources/SpiceChannels/MainChannel.swift:420-436`

**Impact:** `AgentMessageAssembler.feed` does `pending.append(contentsOf: chunk)` before
inspecting any header, and `MainChannel` never checks `AGENT_DATA` against
`vdAgentMaxDataSize` (2048). A non-conforming server can deliver up to a 128 MiB payload
(the channel framing cap), making `pending` grow to that before the first header parse;
a declared `size` then allows another 64 MiB (`maxMessageSize`) assembled message. The
protocol limit is 2 KiB per `AGENT_DATA`, so every byte beyond that is already invalid.

**Fix:** In `MainChannel`, reject `.agentData` payloads larger than
`vdAgentMaxDataSize` (and larger than `maxMessageSize - pendingCount`) before calling
`feed`; optionally cap `pending` inside the assembler before `append`.

**Effort:** S

### CORE-14 — Low — `ChannelSynchronization.wait` can miss the cancellation window and stall 30 s

**File:** `Packages/SpiceKit/Sources/SpiceChannels/ChannelSynchronization.swift:121-139`

**Impact:** The cancellation check (`guard !Task.isCancelled`) happens before the
continuation is installed; the `onCancel` handler calls `finish(id)` which is a no-op if
the waiter has not been registered yet. Cancellation delivered between the check and
`waiters[id] = …` leaves the wait resolvable only by the 30 s timeout (or session
shutdown). The same pattern is handled correctly in `ClipboardDeliveryBuffer.next()` /
`PlaybackEventBuffer.next()`, which re-check cancellation under the state lock after
installing the waiter. The existing test (`ChannelSynchronizationTests.swift:95-109`)
cancels only after the waiter is visible, so it does not cover this window.

**Fix:** Install the waiter inside the lock, then re-check `Task.isCancelled` in the same
locked section and call `finish(id, failure: CancellationError())` immediately if set.

**Effort:** S

### CORE-15 — Low — Concurrent `attachUSB` attempts can fail with `slotBusy` while slots are free

**File:** `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift:345-355`;
reservation at `Packages/SpiceKit/Sources/SpiceChannels/USBRedirChannel.swift:162-169`

**Impact:** `for slot in usbSlots where await slot.isFree` yields once per candidate and
then calls `try await slot.attach(...)`; `attach` reserves the slot and can throw
`slotBusy`. The error propagates out of the loop instead of trying the next free slot, so
two concurrent attach requests (manual USB + ISO mount/auto-share, or USB + emulated
smartcard) that race on the same free slot fail one request with "slot busy" even though
other slots are free. `attachUSBWithLease` is a public API and the controllers do issue
concurrent attach work.

**Fix:** Snapshot free slots, catch `USBAttachError.slotBusy` from `attach` and continue
to the next candidate; only throw `slotBusy` when no candidate succeeded.

**Effort:** S

## Quick wins (≤5, each ≤1 day)

1. **CORE-03** per-channel message caps (one `switch type` in `ChannelConnection.receiveRaw`
   plus a session-wide in-flight counter) — hours, no protocol change.
2. **CORE-08** cursor cache byte budget (one counter, clear at 16 MiB) — hours.
3. **CORE-12** cap `ChannelsList` count at 256 before `reserveCapacity` — minutes.
4. **CORE-13** reject oversized `AGENT_DATA` with the existing
   `WireError.limitExceeded` plumbing — minutes.
5. **CORE-10** exhaustive `ChannelName → ChannelType` switch in
   `SpiceSession.endpoint(for:)` so the compiler forces fail-closed handling — minutes.

## Test gaps

- **Real transport untested.** `SpiceTransportTests` exercises only `MemoryByteStream`,
  `ChannelLinker`, DER/PEM and route selection. There is no test for `NWByteStream`,
  `NetworkConnector`, `HTTPConnectFramer`, `ProxyTargetSlot`, the TLS verify block
  (`anchorsUsable`, `host-subject`, SSL policy) or connect timeouts. A loopback
  `NWListener` (or TLS listener with the existing test cert) would cover the proxy and
  verify paths locally.
- **No session-level timeout/failure injection.** Nothing drops `MAIN_INIT`/
  `CHANNELS_LIST`, fails one critical + one optional channel during `openChannels`
  (CORE-09), or checks that a stalled server produces a `.disconnected` event (CORE-05).
- **Cancellation-before-registration** in `ChannelSynchronization.wait` (CORE-14) is not
  covered; the existing test cancels only after the waiter is installed.
- **`DRAW_OPAQUE` has no fixture or golden test** (CORE-07), and the SpiceWire fuzzer
  (`SpiceWireTests.fuzzDecoders`) never decodes `DrawOpaque`, `DrawRop3` payload edge cases,
  base/main/inputs/cursor messages, `WaitForChannels`, `AudioStart`/`AudioPacket`,
  `VSCMessage` or `AgentMessageAssembler`.
- **Lifecycle/leak semantics untested:** dropping a non-disconnected `SpiceSession`
  (CORE-04), input queue growth with no inputs channel (CORE-06), and per-channel memory
  caps (CORE-03) have no assertions.
- **Reconnect:** `ReconnectPolicyTests` covers classification only; no test drives a
  disconnect/replace through `SessionWindowManager`/`SpiceSession` including ticket wipe,
  USB/smartcard carry-over and stale-session event suppression.

## Things I could not verify

- No build/test run and no live server: all findings are code/reference-source based.
  `swift test`/Xcode results and the app's live behaviour (Proxmox, QEMU) were not
  observed.
- Whether real guest drivers actually emit `DRAW_OPAQUE` with a brush-dependent ROP in
  practice (CORE-07); the server marshals the brush and the reference canvas uses it, but
  I have no capture proving a real-world visual failure.
- `NWConnection` semantics when released without `cancel()`: this determines how much of
  CORE-04/CORE-09 is a true socket leak versus delayed deallocation. Not testable
  read-only.
- Live wire width of playback/record `format`/`mode`: the code reads `enum16` per current
  `spice.proto` (`AudioMessages.swift:38-74`), which matches current `spice-server`
  generated marshallers, but the deployed server version was not captured; the running
  server logs/traffic would settle it.
- TLS SNI behaviour when a proxy tunnel is used (the connection endpoint is the proxy, so
  no target SNI is set). `host-subject`/CA checks are enforced independently, so this is
  not a trust bypass, but I could not check whether a SNI-dependent target behind a
  generic proxy would fail in `Network.framework`'s TLS.
- macOS Network.framework framing under `NWProtocolFramer` re-entrancy (framer `start`
  reading `ProxyTargetSlot.current` on the network queue) was only statically reviewed.
