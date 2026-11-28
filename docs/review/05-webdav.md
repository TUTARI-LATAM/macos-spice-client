# Virtual folder / WebDAV design (commit 3914318)

Scope: evaluate a first "virtual folder" / folder-sync feature for Proxmox using SPICE WebDAV (folder
sharing), and specify a design and work plan. This is a **design document only**: no production code or
tests are changed by this report. It also records which existing files would change and which files
would be added.

## Recommendation (1 paragraph)

Build folder sharing as a **live shared folder** on top of the SPICE `webdav` port channel, in two
stages: (1) a bring-up milestone with a **read-only** in-process HTTP/WebDAV engine, which proves the
port/mux/channel integration and lets us test against real Proxmox + `spice-webdavd` guests; then
(2) the **release MVP with writes** (`PUT`/`MKCOL`/`MOVE`/`COPY`, no `DELETE` of pre-existing files,
strict quotas, session-scoped user consent) because read-only alone overlaps the already-shipped
Mac→guest `FILE_XFER` and does **not** deliver the missing guest→Mac direction that motivates the
feature. The Mac side is a WebDAV **server without a listening socket**: muxed per-`client_id` HTTP
byte streams are fed directly into an in-process engine that reads a `NSOpenPanel`-selected folder
through the existing `com.apple.security.files.user-selected.read-write` entitlement, so no new
entitlement (`network.server`) is needed and the app keeps its no-silent-weakness posture. Folder
permission is **session-only** for the MVP, matching the Downloads watcher precedent (persisting
security-scoped bookmarks needs `com.apple.security.files.bookmarks.app-scope`, which is an explicit
maintainer decision); mirror/explicit-sync semantics (option C) and `CLIPBOARD_FILE_LIST` file
copy/paste are separate, later workstreams. Note that starting this feature requires the maintainer to
authorize widening the AGENTS.md §1 non-goal ("WebDAV (folder sharing) … design for them, don't build
them") and to accept milestone M9.

## Protocol facts and uncertainty

The two layers must not be confused: the SPICE `webdav` channel is a **port channel** carrying a
WebDAV byte stream, and the WebDAV **mux** inside that stream multiplexes several HTTP connections.
The HTTP/WebDAV itself (RFC 4918, HTTP/1.1) is the third layer.

### Verified wire facts

| Fact | Value / layout (little-endian) | Source |
|---|---|---|
| WebDAV channel type | `SPICE_CHANNEL_WEBDAV = 10` (immediately after `SPICE_CHANNEL_PORT = 9`) | `spice-protocol/spice/enums.h`, `enum { SPICE_CHANNEL_MAIN = 1, … SPICE_CHANNEL_WEBDAV }`; already mirrored in `Packages/SpiceKit/Sources/SpiceWire/Constants.swift:19-47` |
| Server port messages | `SPICE_MSG_PORT_INIT = 201` and `SPICE_MSG_PORT_EVENT = 202`; the event message payload is a single `uint8 event` | `spice-protocol/spice/enums.h`, `enum { SPICE_MSG_PORT_INIT = 201, SPICE_MSG_PORT_EVENT, … }`; `spice-common/spice.proto` (`event { uint8 event; }`) |
| Client port message | `SPICE_MSGC_PORT_EVENT = 201`, payload `uint8 event` | `spice-protocol/spice/enums.h`; `spice-gtk/src/channel-port.c` (client event message marshals one `uint8`) |
| Port-init payload | `uint32 name_size`, `name[name_size]` zero-terminated/marshalled, `uint8 opened` | `spice-common/spice.proto`, `channel PortChannel { server: message { uint32 name_size; uint8 *name[name_size] @zero_terminated @marshall @nonnull; uint8 opened; } init = 201; … }` |
| Port event values | `SPICE_PORT_EVENT_OPENED = 0`, `CLOSED = 1`, `BREAK = 2` | `spice-protocol/spice/protocol.h`, `enum { SPICE_PORT_EVENT_OPENED, SPICE_PORT_EVENT_CLOSED, SPICE_PORT_EVENT_BREAK }` |
| Data payload | `SPICE_MSG_SPICEVMC_DATA = 101`, `SPICE_MSG_SPICEVMC_COMPRESSED_DATA = 102`; same numbers client→server | `spice-protocol/spice/enums.h`, `enum { SPICE_MSG_SPICEVMC_DATA = 101, SPICE_MSG_SPICEVMC_COMPRESSED_DATA }`; `spice-common/spice.proto`, `channel PortChannel : SpicevmcChannel` |
| `SPICE_SPICEVMC_CAP_DATA_COMPRESS_LZ4` | channel capability bit 0; the only spicevmc cap | `spice-protocol/spice/protocol.h`; already mirrored in `SpiceWire/Constants.swift:108-111` |
| WebDAV inherits the port channel | `spice.proto`: `channel WebDAVChannel : PortChannel { }` | `spice-common/spice.proto` |
| Port name ↔ channel type | spice-server maps the port name `org.spice-space.webdav.0` to `SPICE_CHANNEL_WEBDAV`; every other spiceport becomes `SPICE_CHANNEL_PORT` | spice-server 2014 patch "Associate org.spice-space.webdav.0 port to webdav channel" (`server/reds.c`), [spice-devel thread](https://lists.freedesktop.org/archives/spice-devel/2014-March/016366.html) |
| WebDAV mux (inner protocol) | One frame = `int64 client_id` (LE) + `uint16 size` (LE) + `size` bytes; `size == 0` means "that client went away/EOF"; max `size` is `G_MAXUINT16 = 65535` per frame | `spice-gtk/src/channel-webdav.c` (`mux_msg_flushed_cb`, `client_start_read`, `size_read_cb`, `MAX_MUX_SIZE G_MAXUINT16`, `GINT64_TO_LE`/`GUINT16_TO_LE`, zero-size removes the client) |
| Port open/close state | `PORT_INIT.opened = 1` makes the port channel emit `OPENED`; `PORT_EVENT` updates opened state; receiving data also implies opened. spice-gtk's WebDAV channel starts its demux on `OPENED` and cancels/removes all clients on any other event | `spice-gtk/src/channel-port.c` (`port_handle_init`, `port_handle_event`, `port_handle_msg`), `channel-webdav.c` (`port_event`) |
| Client port events | Clients must only send events strictly greater than `CLOSED` (i.e. `BREAK`); `OPENED`/`CLOSED` are managed by connection state. spice-gtk's WebDAV channel never sends one | `spice-gtk/src/channel-port.c` (`spice_port_channel_event` asserts `event > SPICE_PORT_EVENT_CLOSED`) |
| Host/guest topology | The Mac runs the WebDAV server (phodav, in process, one stream per `client_id`); the guest's `spice-webdavd` is the guest-side local endpoint for the mount (Proxmox docs call it a local WebDAV server at `localhost:9843`) and forwards HTTP bytes over the channel. Per `spice-gtk`, each guest client is handed to `soup_server_accept_iostream` over a pipe — there is **no TCP listener on the client** | `spice-gtk/src/channel-webdav.c` (`start_client`, `phodav_server_get_soup_server(spice_session_get_webdav_server(session))`) |
| Guest mount point | `spice-webdavd` exposes the shared folder as `http://localhost:9843` inside the guest | Proxmox VE docs patch "add spice enhancements documentation", [pve-devel](https://lists.proxmox.com/pipermail/pve-devel/2019-October/039427.html); same text in [docs/PROXMOX.md](../PROXMOX.md) §4.6 |

The practical consequence for this codebase: `ChannelConnection` already delivers channel-specific
messages (`SpiceWire/MessageTypes.swift` only needs the missing port numbers 201/202), and the
existing `SpiceVMCMessage.data = 101` enum already covers the WebDAV data messages.

### Proxmox prerequisites and failure modes

- Admin side: Proxmox VE VM option **"Spice Enhancements" → Folder Sharing**
  (`qm set <vmid> -spice_enhancements foldersharing=1`). qemu-server then appends a spiceport chardev
  and a virtio-serial port on the vdagent serial bus:
  `-chardev spiceport,id=foldershare,name=org.spice-space.webdav.0` and
  `-device virtserialport,chardev=foldershare,name=org.spice-space.webdav.0`
  (qemu-server commit "fix serial-bus for spice foldersharing" moved it in front of the other SPICE
  devices, [pve-devel](https://lists.proxmox.com/pipermail/pve-devel/2019-October/039467.html)). The
  option is admin-controlled; a normal console user cannot enable it.
- Guest side: install/start `spice-webdavd` (Linux package; Windows build, verify packaging in the
  target virtio-win release). Without the daemon the guest has no local WebDAV endpoint at all.
- Server side: spice-server must contain the 2014 name→`WEBDAV` mapping. All Proxmox versions in
  scope do; a very old/distro-patched spice-server might list the port as generic `SPICE_CHANNEL_PORT`
  (type 9). See "Open decisions" — the MVP does not link unknown port channels.
- Failure modes:
  - **Foldersharing off**: the main channel list has no type-10 channel, so the client never links
    anything, shows folder sharing as unavailable, and nothing else changes. This is the correct
    no-attack-surface default.
  - **Foldersharing on, daemon missing/not started**: the channel links, `PORT_INIT` arrives with
    `opened = 0`, and no HTTP data ever flows. The UI must show "waiting for `spice-webdavd` in the
    guest" (not an error, and never a session failure).
  - **Daemon started after the session connected**: the server emits `PORT_EVENT OPENED`; the client
    must start serving without reconnecting (acceptance test below).
  - **Daemon stopped/crashed**: `PORT_EVENT CLOSED` (or `BREAK`); drop all HTTP clients and return to
    waiting state; the VDI session stays up.
  - **Guest `WebClient` service not running (Windows)**: guest-side mount fails; not a client bug —
    document it, and detect only through the absence of requests.

### What this is *not*: copy/paste files (`CLIPBOARD_FILE_LIST`) ≠ folder sharing

These are two different mechanisms built on the same WebDAV endpoint and must stay separate in
scope, UX, security review and tests:

| | Folder sharing (this document) | `CLIPBOARD_FILE_LIST` file copy/paste |
|---|---|---|
| Transport | SPICE `webdav` channel + the Mac's WebDAV server | vdagent messages over the main channel; paths refer to the phodav/WebDAV tree |
| Direction | **Bidirectional**: guest reads and (when enabled) writes the shared folder while mounted | **Mac → guest only**: guest announces a list (`copy`/`cut` + NUL-separated UTF-8 absolute paths inside the phodav tree, `spice-protocol/spice/vd_agent.h`, `VD_AGENT_CLIPBOARD_FILE_LIST`); the guest file manager mounts the WebDAV tree and turns the list into `text/uri-list`. The vdagent commit that added it explicitly says copying files from the guest side to the client is not supported |
| UX | Persistent mounted folder for the whole session | Cmd+C in Finder / "Copy files" then paste in the guest; temporary lifetime tied to clipboard ownership |
| Guest requirement | `spice-webdavd` | `spice-vdagent` with file-list support **and** `spice-webdavd` (for the mount), plus the same WebDAV server |
| Status here | Not implemented (this design) | Not implemented; a separate workstream (`docs/PLAN-EQUIPO.md`, C1), needs a read-only WebDAV server but is not a prerequisite for it |
| Review focus | filesystem writes/deletes, path escape, quotas | clipboard freshness/ownership, temporary file lifetime, list validation, no reverse-direction promise |

Likewise, the existing Mac→guest `FILE_XFER` (`sendFile`, drag & drop) already covers single-file
sending; WebDAV is not needed for that direction and must not be described as replacing it.

### Uncertainty register (state before coding)

| # | Uncertainty | How to resolve |
|---|---|---|
| U1 | `PortInit.name_size` byte count semantics: whether it includes the trailing NUL. `spice.proto` declares `@zero_terminated`, and `channel-port.c` treats `name` as a C string, so the NUL is inside the counted buffer; exact inclusion must be confirmed with one capture | Unit test both plausible decoders against a real Proxmox capture (sanitized) or spice-server trace; decoder must require the last byte to be `0` and reject otherwise |
| U2 | Whether a `PORT_EVENT OPENED` is reliably sent when the daemon opens after channel link, and whether Proxmox ever sends data before `opened = 1` | Live hot-start test; spec already implies data-implies-opened, so the engine accepts data as opened |
| U3 | Whether normal teardown sends `CLOSED`, `BREAK`, or nothing before `DISCONNECTING` | Live test; treat any channel exit as closed and revoke clients |
| U4 | Which HTTP quirks the guest HTTP clients use: chunked request bodies, `Expect: 100-continue`, absolute-form request targets, keep-alive, `LOCK` | Capture real request streams from Linux (`gvfs`/`davfs2`) and Windows `WebClient`, sanitize, add fixtures |
| U5 | Whether Windows guest **writes** require WebDAV class 2 (`LOCK`/`UNLOCK`) and `MS-Author-Via`; class 1 may be enough for read-only mounts | Test before claiming Windows write support; see open decisions |
| U6 | Whether persisting the chosen folder across app launches/reconnects needs `com.apple.security.files.bookmarks.app-scope` (Apple docs/community report it is required to hand out `.withSecurityScope` bookmarks; this repo's Downloads watcher deliberately avoids it) | Maintainer decision; MVP is session-only and does not attempt a bookmark |
| U7 | Whether `spice-webdavd` for Windows is shipped in the virtio-win release the users have, and its mapping/URL details | Verify on a Windows test VM; document supported guest versions |
| U8 | Whether a WebDAV entry's channel `id` is always 0; whether Proxmox could ever list two WebDAV channels | Do not hardcode id; link at most one entry, any id, log private |
| U9 | Whether the server expects a client `SPICE_MSGC_PORT_EVENT` (spice-gtk only allows `BREAK`); whether omitting it stalls the guest | Omit in MVP; verify with live mount. Add `BREAK` only if the guest stalls and a spec/code reference justifies it |
| U10 | Exact `getetag`/`Last-Modified`/content-type expectations of Windows `WebClient` and macOS/Linux clients | Real-client tests; keep ETag opaque but stable, dates RFC 1123 GMT |
| U11 | PVE 9 UI label/availability of `spice_enhancements foldersharing` on the target cluster | Verify against the deployment used for acceptance, not against docs alone |

## Options and tradeoffs

Baseline to compare against: do nothing (keep `FILE_XFER` + ISO + USB mass storage). COMPARACION-SPICE
§6 is explicit that the only in-protocol way for the **guest to write to the Mac** is a shared folder;
SMB/NFS/SSH/cloud are out-of-band workarounds.

### A — Minimal read-only WebDAV server for a user-selected folder

- Methods: `OPTIONS`, `PROPFIND` (Depth 0/1), `GET`, `HEAD`; no writes, no locks.
- Work: port/mux channel (~2-3 d), HTTP/1.1 engine (~4-6 d of the module), read-only WebDAV
  methods/filesystem provider (~4-5 d), UI/sandbox (~2-3 d), plus tests/review.
- Security: lowest risk — the guest can only read files inside a folder the user explicitly chose;
  no mutation, no path creation, no delete/overwrite, no data-loss class of bugs. Still needs
  symlink/traversal/limits/hostile-parser hardening.
- UX/value: a mounted read-only folder is convenient for large Mac→guest reads without repeated
  `FILE_XFER`, but it **does not** give guest→Mac, and it overlaps the existing file sender. It is
  valuable as a protocol bring-up and as an optional "share read-only" mode.
- Recommendation: milestone, not release.

### B — Read-write live shared folder (user-selected folder, mounted in the guest)

- Adds `PUT` (chunked bodies, temp file + atomic rename), `MKCOL`, `MOVE`, `COPY`; policy for
  `DELETE`, overwrite and conflicts; quotas/disk-space checks; `If-Match`/ETag; no locks in the first
  phase. Optional: keep last-version backups and move guest deletes to the macOS Trash.
- Work: +6-8 d engine/policy, +2-3 d tests, +Windows `LOCK` later.
- Security: the interesting risk. A hostile guest can fill the disk, overwrite documents, or try to
  escape the root. Mitigations below (read-write off by default per session; guest-owned-only
  delete/overwrite; atomic writes; quotas; `O_NOFOLLOW`; no path creation via symlinks; provenance
  cap). There is still a data-loss surface for files the user explicitly lets the guest overwrite.
- UX/value: this is the feature users actually ask for ("copy a file out of the VM"). Bidirectional
  while the session is connected, no extra agent beyond `spice-webdavd`; matches the official
  remote-viewer behavior.
- Recommendation: **the release MVP**, after A.

### C — App-managed mirror / explicit sync ("virtual folder", not live)

- The WebDAV root is an app-owned staging directory inside the sandbox container, not the user's
  real folder. Explicit actions: "Import folder…" copies the user's folder into staging, the guest
  mounts/edits it freely, then "Apply changes to Mac…" copies back with a conflict list
  (added/modified/deleted) and per-item or bulk review.
- Work: roughly B's write path **minus** the risky in-place policy, **plus** a copy/sync engine,
  change detection, conflict UI, storage management: +6-10 d over B (and more UX design).
- Security: strongest story — the guest never touches user data directly; delete/overwrite inside
  staging is disposable; the app controls what is written back. Requires no security-scoped access
  for serving (container dir), only for import/export.
- UX/value: extra mental model ("why two folders?"), duplicated storage, staleness, slower start for
  big folders, conflict review. It is honestly closer to "folder sync" than a mount, and it is what
  some users mean by "virtual folder", but it is a different product decision.
- Recommendation: defer; revisit after B has shipped and users complain about in-place writes. B's
  engine can later back C by swapping the directory provider target.

### Comparison summary

| Criterion | A (read-only) | B (live RW) | C (mirror/explicit sync) |
|---|---|---|---|
| Protocol/channel work | same | same | same |
| WebDAV engine work | small | large | large-minus-policy-plus-sync |
| Data-loss risk | none from guest | medium (mitigated) | low |
| Closes guest→Mac gap | no | **yes** | yes, but manually |
| UX complexity | low | medium | high |
| Guest compatibility risk | low | medium (locks/content types) | medium |
| Estimated effort (1 dev) | ~20-26 eng-days total (incl. channel bring-up) | +10-14 on top of A | +6-10 on top of B |
| Recommendation | bring-up milestone | **MVP** | defer |

Also considered and rejected for now: exposing a random localhost TCP port for the WebDAV server
(in spice-gtk the shared directory is served by in-process phodav, which receives one socketpair per
guest client from the channel; no listener is required for this path, so adding one here would only
add `com.apple.security.network.server`, a local attack surface and a second permission story),
full RFC 4918 (`PROPPATCH`, `LOCK` in MVP, ACLs), and running an external WebDAV daemon (new
dependency; AGENTS requires approval and native code).

## MVP design (sequence, components, limits, errors)

MVP = "live shared folder": the guest mounts the user-selected folder; read-only by default, with an
explicit per-session "allow the guest to write" switch. Read-only is implemented first (M9a) and
write support follows in the same milestone (M9b) before any documentation claims bidirectional
file access.

### End-to-end sequence

```
guest app / file manager
        │ mounts dav://localhost:9843 (gvfs/davfs2) or \\…\ (Windows WebClient)
        ▼
spice-webdavd (guest)      accepts local HTTP connection, assigns client_id, forwards raw HTTP bytes
        │  virtio-serial port org.spice-space.webdav.0
        ▼
spice-server               advertises SPICE_CHANNEL_WEBDAV (type 10) in MAIN_CHANNELS_LIST;
        │                  after link sends PORT_INIT(name, opened); later PORT_EVENT
        ▼  SPICE (TLS unless .vv routes it plain) + MINI_HEADER framing
WebDAVChannel (Mac, actor)  PORT_INIT/PORT_EVENT → state; SPICEVMC_DATA=101 → mux demux
        │                  one HTTPConnection per int64 client_id
        ▼
in-process HTTP/WebDAV engine   request parse → method dispatch → SharedDirectory provider
        │                        (read-only or write policy, quotas, path policy, O_NOFOLLOW)
        ▼
NSOpenPanel-selected folder   user-selected read/write access; session-scoped security scope
```

Response path is the mirror image: engine emits ≤64 KiB chunks, mux encodes `client_id + uint16 size`,
`SPICE_MSGC_SPICEVMC_DATA=101` sends them; `size == 0` closes that guest connection.

### Components and files

New (recommended module split keeps `SpiceWire` pure):

| File | Contents |
|---|---|
| `Packages/SpiceKit/Sources/SpiceWire/PortMessages.swift` | `PortServerMessage` (init 201, event 202), `PortClientMessage` (event 201), `PortInit` decoder (`name_size`, NUL-terminated name, `opened: UInt8`), `PortEvent` decoder/encoder, `PortEventKind` (opened/closed/break) |
| `Packages/SpiceKit/Sources/SpiceWire/WebDAVMux.swift` | `WebDAVFrame` (`clientID: Int64`, `data: [UInt8]`, empty = EOF), incremental `WebDAVMuxDecoder` (byte stream, bounded pending buffer) and `encodeFrame` (rejects >65535 and splits larger chunks into multiple frames) |
| `Packages/SpiceKit/Sources/WebDAV/HTTPRequest.swift` | Pure HTTP/1.1 request-line + header parser; rejects ambiguous framing (CL+TE, duplicate/negative lengths, obs-fold), limits line/header sizes |
| `Packages/SpiceKit/Sources/WebDAV/HTTPResponse.swift` | Status line/header serialization, `Content-Length`, `Last-Modified`, `ETag`, `DAV`, `Allow`, `Date`; no chunked responses needed (all bodies are sized) |
| `Packages/SpiceKit/Sources/WebDAV/HTTPConnection.swift` | Per-`client_id` state machine: request → body streaming (identity or chunked, `100-continue`) → dispatch → keep-alive/close; bounded input buffer |
| `Packages/SpiceKit/Sources/WebDAV/WebDAVMethods.swift` | `OPTIONS`, `PROPFIND` (Depth 0/1; 403 for infinity), `GET`, `HEAD`; write phase adds `PUT`, `MKCOL`, `MOVE`, `COPY`; `DELETE` behind the guest-owned policy |
| `Packages/SpiceKit/Sources/WebDAV/WebDAVPropertyList.swift` | `multistatus` XML generation with correct escaping and href percent-encoding; no XML parsing of incoming bodies in MVP (request bodies ignored) |
| `Packages/SpiceKit/Sources/WebDAV/SharedDirectory.swift` | Provider protocol + filesystem implementation: canonical root, lexical path validation, `lstat`/skip/deny symlinks, `open(O_NOFOLLOW)` streaming reads, atomic writes, quotas, provenance, disk-space checks |
| `Packages/SpiceKit/Sources/WebDAV/SharedDirectoryLimits.swift` | Central limit constants and the `SharedFolderPolicy` (read-only / allow-guest-write / allow-overwrite) |
| `Packages/SpiceKit/Sources/SpiceChannels/WebDAVChannel.swift` | Actor: channel receive loop, port state machine, demux/mux, client table, bounded outbound queue, engine wiring, revocation/close |
| `App/Session/FolderShareController.swift` | MainActor UI state: `NSOpenPanel`, session-scoped security scope start/stop with generation token, read-only/write switch, pending selection, event consumption, error text |

Existing files changed (small, localized):

| File | Change |
|---|---|
| `Packages/SpiceKit/Package.swift` | Add `WebDAV` target, `WebDAVTests` test target; add `WebDAV` to `SpiceChannels` and `SpiceKit` dependencies (`build` owns the edit) |
| `Packages/SpiceKit/Sources/SpiceChannels/ChannelConnection.swift` | Optional hardening only: allow a per-channel maximum message size (WebDAV rejects >~128 KiB before it becomes a large allocation); default stays 128 MiB |
| `Packages/SpiceKit/Sources/SpiceKit/SpiceSession.swift` | Link the `webdav` channel in `openChannels` (singleton, optional; link at session start because Proxmox tickets expire), pass empty channel caps, add `.webdav` to the optional-channel catch list and `attach`, add `folderShareEvents` + `setSharedFolder(_:)`/`revokeSharedFolder()`, close/revoke in `teardown` and on optional-channel exit |
| `App/Session/SessionController.swift` | Own `FolderShareController`, start/stop it, route new session events, include folder state in reconnect UX (permission is not carried over) |
| `App/Session/SessionView.swift` | `FolderShareToolbarItem` (state: unavailable / waiting for guest / serving read-only / serving read-write / failed; "Choose Folder…", "Allow guest to write", "Stop Sharing"), alert handling, accessibility labels |
| `App/Session/AppSettings.swift` | Optional `allowGuestWrites` default (`false`) and/or "offer folder sharing in new sessions" (`true`); no persistence of folder paths |
| `App/Help/ClientHelpContent.swift` | Update "Clipboard & Files", "Capabilities & Prerequisites" to describe the feature and its Proxmox/guest prerequisites only when implemented |
| `SpiceClient.xcodeproj/project.pbxproj` | Register the new `App/Session/FolderShareController.swift` in the app target (`build`; SwiftPM targets are picked up automatically) |
| `AGENTS.md`, `docs/COMPARACION-SPICE.md` §6.3, `docs/PROXMOX.md` §4.6/checklist, `docs/PLAN-EQUIPO.md`, `docs/CLIENT_CAPABILITIES.md`, `README.md` | Scope/status updates after maintainer approval; keep the "no bidirectional claim until M9b is verified" rule |

No changes: `App/Resources/Info.plist`, `App/Resources/SpiceClient.entitlements`, `SessionWindowManager`
(no new document types or entitlements).

### Session / channel integration details

- **Link decision.** `SpiceSession.openChannels` filters the server list; add a `.webdav` case that
  links **at most one** entry (any id; dedupe already happens for exact pairs), mirrors the existing
  optional-channel handling for usbredir/smartcard (a failed link must not fail the session), and
  caps channel caps to an empty `CapabilitySet()` (no LZ4 for WebDAV in MVP).
- **Why link at start even before a folder is chosen.** All channels must link with the one-time
  ticket; Proxmox tickets expire in ~30 s, so a channel cannot be linked when the user later picks a
  folder. Link whenever the server offers it; the engine serves nothing until a folder is chosen
  (503), so an unused channel exposes only the bounded HTTP parser. Add an app preference later to
  skip linking entirely if desired.
- **Channel name discovery.** The main channels list carries only `(type, id)`; the FQDN arrives in
  `PORT_INIT`. MVP accepts any name on a type-10 channel (the channel type is server-authoritative),
  logs the name `.private`, and records whether it equals `org.spice-space.webdav.0` for diagnostics.
  Generic `SPICE_CHANNEL_PORT` (type 9) entries are **not** linked; doing so would require opening
  unknown port services just to discover their names.
- **Ordering and synchronization.** The channel is linked through the existing `ChannelOpener`/
  `ChannelSynchronization`, so `WAIT_FOR_CHANNELS` barriers involving it behave like every other
  channel, and the receive loop calls `messageHandled()` at the top of each iteration (same pattern as
  `USBRedirChannel.swift:102-125`). This matters because display/agent barriers must not deadlock
  behind an HTTP upload.
- **Compressed data.** Do not advertise `SPICE_SPICEVMC_CAP_DATA_COMPRESS_LZ4` for this channel. If a
  `SPICE_MSG_SPICEVMC_COMPRESSED_DATA` (102) arrives anyway, close the webdav channel (bounded, log
  once) instead of feeding a compression stream the server was never asked to use.
- **State machine.** `linked → init(name, opened) → open|waiting`; `PORT_EVENT OPENED`/`CLOSED`/
  `BREAK` transition between open/waiting; receiving data while waiting implicitly opens (mirroring
  `channel-port.c`); channel EOF/`DISCONNECTING` → failed; never fatal to the session.
- **Events.** Add `SessionEvent.folderSharingAvailable(Bool)` and a dedicated
  `AsyncStream<FolderShareEvent>` (`.waitingForGuest`, `.ready`, `.serving(readOnly:)`,
  `.revoked`, `.failed(String)`). Server-supplied text and paths are logged `.private`, sanitized
  and truncated, per AGENTS §9.
- **Selection API.** `setSharedFolder(_ folder: SharedFolder?)` where `SharedFolder` is a Sendable
  value (root `URL`, `policy`); the App owns the security scope and calls it only while access is
  held; changing the folder closes existing guest HTTP connections (send `size 0` frames) before
  switching the provider; revocation is synchronous with respect to new request admission.
- **Cancellation / teardown.** `SessionController.stop()`, window close, VDI end and channel failure
  all call `FolderShareController.stop()` → `session.revokeSharedFolder()` → `channel.close()` →
  provider released, guest clients closed, security scope stopped exactly once (generation token so
  an old release cannot revoke a new selection).
- **Reconnect.** A new session has no folder permission. Carry only an in-memory UX hint (last path
  per VM/session) and prompt to choose again; do not silently re-use or persist access (see open
  decisions on the bookmark entitlement).

### HTTP/WebDAV engine behavior

- HTTP/1.1; support HTTP/1.0 requests; `Connection: close` honored; otherwise keep-alive per
  `client_id`. Sequential request processing per connection (no pipelining parallelism; buffer at
  most one queued request).
- `OPTIONS`: `DAV: 1` (read-only) or `DAV: 1` plus write methods in `Allow`, `MS-Author-Via: DAV`,
  `Allow: OPTIONS, GET, HEAD, PROPFIND` (+ `PUT, MKCOL, MOVE, COPY` in the write phase),
  `Content-Length: 0`.
- `PROPFIND`: answer `207 Multi-Status`; Depth 0 or 1, otherwise 403 (avoid unbounded tree walks).
  Return a fixed property set
  (`resourcetype`, `getcontentlength`, `getlastmodified`, `getetag`, `getcontenttype`,
  `creationdate`; `supportedlock`/`lockdiscovery` only if locks are implemented later). Incoming XML
  bodies are ignored in MVP (allprop-style response); no XML parser, no external entities.
- `GET`/`HEAD`: open with `O_NOFOLLOW`, `fstat`, set `Content-Length` from the stat size, stream
  exactly that many bytes in ≤64 KiB chunks; if the file shrinks mid-read, close the guest connection
  (do not send a short body as success). No `Range` support in MVP (document; add if a tested client
  needs it).
- `PUT`: validate parent, policy and quota **before** accepting the body (send `100 Continue` only
  after validation or reject with 403/409/413); stream body to `.<name>.spice-part-<uuid>` in the
  same directory with bounded buffers, enforce the declared/actual size, `fsync` optional, then
  atomic `rename`; honor `If-Match`/`If-None-Match: *`; on error remove the temp file.
- `MKCOL`: single missing component only (no implicit parents), policy/ownership checks, depth and
  count limits.
- `MOVE`/`COPY`: `Destination` must be a same-origin absolute path under the root (reject
  scheme/host, `..`, percent-encoded separators, symlinked parents); `Overwrite: F/T` semantics and
  the overwrite policy; `COPY` bounded by depth/count/byte budget; `MOVE` is a rename when possible,
  otherwise denied (no recursive copy-delete in MVP).
- `DELETE`: denied for pre-existing user files; files/dirs **created by the guest this session** may
  be deleted, preferably via `FileManager.trashItem` (recoverable). If the provenance set is full,
  refuse new creations instead of forgetting ownership.
- `LOCK`/`UNLOCK`/`PROPPATCH`: 405/501 with `Allow` in the first write phase (Linux clients should
  cope; Windows write is only claimed after class-2 support — see open decisions).
- No authentication: the SPICE channel is the trust boundary; never accept guest-supplied Basic/Digest
  credentials or expose them in logs.

### Limits (proposed MVP numbers; tune with measurements, add regression tests)

| Limit | Value | Rationale |
|---|---|---|
| WebDAV mux data per frame | ≤ 65 535 (protocol u16) | Wire limit; larger engine output is split across frames |
| WebDAV SPICE message accepted | ≤ 131 072 bytes | One frame + overhead; anything larger is a protocol violation for this channel |
| Demux pending buffer | ≤ 131 072 bytes | Header splitting tolerance without unbounded buffering |
| Concurrent guest HTTP connections | ≤ 8 | Real clients use 1-4; hard cap defence |
| HTTP request line / header block / header count | 8 KiB / 32 KiB / 100 | Parser DoS bounds |
| HTTP request body (guest → Mac) | `PUT` ≤ 512 MiB per file; total guest writes ≤ 4 GiB/session; free space reserved ≥ 256 MiB | Quota + 507 when low |
| Guest-created entries | ≤ 2 000 files/dirs/session; path depth ≤ 32; path length ≤ 1 024; name ≤ 255 UTF-8 bytes | Provenance tracking and FS bounds |
| `PROPFIND` results | ≤ 5 000 entries per request (partial multistatus + 507 if more) | Bound XML size/CPU |
| Outbound queue | ≤ 256 KiB per client, ≤ 1 MiB per channel | Stalled guest cannot pin memory |
| Read throughput response chunk | 64 KiB | Fits one mux frame, bounded memory |
| Idle client timeout | 120 s; no progress on `GET`/`PUT` 30 s | Slowloris/abandoned mounts |
| Hostile-server text in logs | sanitized + `.private`, ≤ 128 chars | AGENTS §9 |

### Errors and user-facing states

| Condition | Channel/engine behavior | UI |
|---|---|---|
| No webdav channel offered | never linked | "Folder sharing isn't available for this VM. Enable Spice Folder Sharing on the VM." |
| Channel linked, guest daemon absent | waiting | "Waiting for `spice-webdavd` in the guest. Install and start it there." |
| No folder chosen | HTTP 503 (bounded) | "Choose a folder to share…" |
| Folder revoked / session closed | clients closed, provider released | "Folder sharing stopped." |
| Malformed mux/HTTP/frame burst | close the offending guest client; close the channel only on protocol violation | "Folder sharing stopped unexpectedly" (session stays connected) |
| Policy/quota violation | 403/409/413/507 to the guest | guest sees the error; Mac shows a non-modal counter/notice |
| Guest write while read-only | 403 | guest file manager shows permission error |
| Low disk space | 507, no write | notice: free space required |

### UI surface

Toolbar item next to "Send Files", only when the channel exists: state label + menu with "Choose
Folder…", "Allow guest to write" (default off, per-session; can be disabled by policy),
"Stop Sharing", "Reveal in Finder". Announce state changes with `NSAccessibility` like the USB/
smartcard controllers. Do not persist folder paths or display them in logs at info level.

## Security model

- **Sandbox / entitlements.** Use only the existing `com.apple.security.files.user-selected.read-write`
  (folder chosen via `NSOpenPanel`) and `com.apple.security.network.client` (the SPICE channel).
  No local listening socket → no `com.apple.security.network.server`. No USB/smartcard/audio changes.
  `Info.plist` unchanged. The entitlement file must stay byte-identical in the diff.
- **Permission lifetime.** Session-only, matching `App/Downloads/DownloadWatcher.swift:17` ("Folder
  permission is intentionally session-only; no bookmark entitlement is needed"). `startAccessing…`
  and `stopAccessing…` are balanced by a generation token in `FolderShareController`; queued
  selections release on cancel; only the active owner releases its own scope. Reconnect/relaunch
  requires choosing the folder again. Persisting a bookmark requires
  `com.apple.security.files.bookmarks.app-scope` and an explicit maintainer decision (U6).
- **Read-only default.** Writes require an explicit per-session switch; there is no auto-write mode.
  Read-only mode still allows the guest to read everything inside the chosen folder — the UI must say
  so plainly before sharing ("Everything in this folder, including hidden files, becomes readable by
  the guest while shared").
- **Path handling.** Canonicalize the root once (`resolvingSymlinksInPath`, must be a directory,
  must not be a symlink); for each request, reject non-canonical/empty paths, `.`/`..` segments,
  NUL/control characters, over-long components and depth; percent-decode exactly once and reject
  encoded `/`/`\` inside components; build all paths relative to the root with directory file
  descriptors and `openat`-style traversal where practical; final check that the resolved path stays
  under the root; open regular files with `Darwin.open(O_RDONLY|O_NOFOLLOW)`.
- **Symlinks, aliases, special files.** Symlinks are never followed and never listed as target
  content (deny 403/ignore). Do not create symlinks. `lstat` before every access; reject
  sockets/fifos/devices and directories on `GET`. macOS aliases are ordinary files (harmless);
  packages are directories. Hard links inside the folder are treated as normal files (they are
  inside the shared root by construction). Document that sharing a folder shares everything in it,
  including subfolders.
- **Case/normalization.** APFS is usually case-insensitive and Unicode-normalizing; two guest names
  may map to the same entry. Never use guest strings as keys for security decisions; re-resolve by
  filesystem operation and treat unexpected collisions as 409.
- **Hostile guest.** The guest controls every byte of the HTTP stream and every mux header: bounded
  parsers, no XML entity/DTD processing, no regex over unbounded input, one in-flight request per
  client, global file-op concurrency cap, no shell/process spawning, no `mmap` of untrusted sizes,
  no trusting `Content-Length`, and bounded outbound queues. A malicious guest must only be able to
  degrade or stop the folder-sharing channel, never the VDI session (optional-channel semantics, like
  usbredir/smartcard).
- **Writes (M9b).** Deny by default for pre-existing files; `DELETE` only for guest-created paths and
  via Trash; atomic temp+rename; `If-Match` respected; provenance set bounded; optional
  backup-on-overwrite in the app container (≤256 MiB, pruned) is recommended but can be deferred;
  free-space floor checked before accepting a body. Guest-created files keep the user's default
  permissions; never set executable bits, never write outside the root, never follow symlinks
  created between checks (writes cannot create symlinks).
- **Encryption.** Route the channel like any other: with both a plain and TLS port, `.vv`
  `secure-channels` unspecified/all picks TLS (existing `SpiceEndpoint.route(for:)`); if the channel
  is routed plain, folder contents cross the network unencrypted, so show a one-time notice in the
  folder-share UI (the app's existing "connect without encryption" warning covers the session but
  predates the folder choice). Never downgrade `secure-channels`; no skip-verification path.
- **Logging/privacy.** Log channel state, byte counts, HTTP status and bounded error categories;
  redact paths, filenames (or log them `.private` only), never log file contents, never copy guest
  file data into diagnostics. No new store of user paths in UserDefaults.
- **Licensing.** Only transcribe constants/layouts from the BSD `spice-protocol` headers. `spice.proto`
  and `spice-gtk`/`spice-webdavd`/phodav are LGPL and are **behavioral references only** — no code
  (including parser/handler code) may be copied into this repo; write the engine from RFC 4918/
  RFC 7230-7235 and verify with sanitized fixtures. No new SPM dependencies.

## Work breakdown / estimates

Estimates are engineer-days for one developer familiar with this repo, including unit tests and
review fixes, excluding maintainer decision latency. Roles follow `docs/PLAN-EQUIPO.md`.

| ID | Work | Owner | Depends | Est. | Deliverable / write scope |
|---|---|---|---|---|---|
| W0 | Approve non-goal/scope change; open decisions below | lead | — | 0.5 | AGENTS §1/§6, PLAN-EQUIPO |
| W1 | Port channel codecs + WebDAV mux (pure) | wire | — | 2–3 | `SpiceWire/PortMessages.swift`, `SpiceWire/WebDAVMux.swift`, `SpiceWireTests/{PortMessages,WebDAVMux}Tests.swift` |
| W2 | HTTP/1.1 codec + per-connection state machine (pure, no IO) | webdav | — | 3–4 | `WebDAV/{HTTPRequest,HTTPResponse,HTTPConnection}.swift`, `WebDAVTests/HTTPParserTests.swift`, `Package.swift` (with build) |
| W3 | `WebDAVChannel` actor + demux/mux + limits/backpressure + port state machine | webdav | W1,W2 | 4–5 | `SpiceChannels/WebDAVChannel.swift`, `SpiceChannelsTests/WebDAVChannelTests.swift` |
| W4 | Read-only WebDAV methods + filesystem provider + path/symlink policy | webdav | W2 | 5–6 | `WebDAV/WebDAVMethods.swift`, `WebDAVPropertyList.swift`, `SharedDirectory.swift`, `WebDAVTests/*ReadOnly*`, `PathPolicyTests` |
| W5 | Session + app integration (channel link, events, controller, toolbar, settings, Help) | webdav + build | W3,W4 | 3–4 | `SpiceSession.swift`, `SessionController.swift`, `SessionView.swift`, `AppSettings.swift`, `FolderShareController.swift`, `ClientHelpContent.swift` |
| W6 | Write path: `PUT`/`MKCOL`/`MOVE`/`COPY`, provenance/policy, quotas, atomic writes, Trash | webdav | W4 | 6–8 | `WebDAV/*`, `WebDAVTests/*Write*`, limits tests |
| W7 | Security review/fuzz/limits regression + docs | qa | W3–W6 | 3–4 | fuzz tests, `docs/CLIENT_CAPABILITIES.md`, `COMPARACION-SPICE` §6.3, `PROXMOX` §4.6, README/Help claims gate |
| W8 | Live acceptance: Proxmox + Linux (gvfs/davfs2) + Windows; sanitized fixtures; perf | qa + lead | W5 (read-only), W6 (write) | 3–5 | acceptance evidence, `Tests/Fixtures/webdav/` |
| W9 | Milestone bookkeeping, AGENTS/PLAN updates, release notes | lead | W7,W8 | 1–2 | AGENTS, PLAN-EQUIPO, this report's status |

Dependency graph: `W0 →` everything; `W1, W2 → W3`; `W2 → W4`; `W3+W4 → W5`; `W4 → W6`;
`W5 (+W6) → W7/W8`; `W7/W8 → W9`.

Totals: **read-only bring-up (W0-W5 + read-only part of W7/W8) ≈ 20–26 eng-days (~4–5 weeks)**;
**write MVP (W6 + extra W7/W8) ≈ 10–14 eng-days**; full MVP ≈ **30–40 eng-days (~6–8 weeks)** for
one developer, plus review. Parallelizable: W1 and W2 are independent; W4 can start with W2 before
W3 finishes; W5 needs W3/W4 but its UI scaffolding can start earlier.

### What to defer explicitly

- Mirror/explicit-sync mode (option C), multiple shared folders (one per session; one `webdav`
  port is what Proxmox offers), folder persistence/bookmarks (entitlement decision).
- `LOCK`/`UNLOCK`, `PROPPATCH`, `Range`, MIME/metadata editing, ACLs, quota persistence across
  sessions, recursive `COPY` beyond the limit, Windows write claims until class-2 support is tested.
- `CLIPBOARD_FILE_LIST` (separate C1 workstream; Mac→guest only), guest→Mac "copy/paste" (does not
  exist in the protocol — the shared folder is the answer).
- Read-only "share folder" as a headline feature (it is a milestone; optionally expose it behind a
  setting if W5 ships before W6).

### Risks

| Risk | Impact | Mitigation |
|---|---|---|
| Deployed spice-server lacks the webdav port mapping / PVE old or patched | feature never offered | Verify on target cluster first (W0); UI states prerequisites; no workaround in MVP |
| Guest daemon absent (especially Windows packaging) | feature unusable in common guests | Help/docs; acceptance requires installed daemon; capture exact package/version |
| Windows write needs `LOCK` class 2 | Windows guest cannot save via the mount | Phase it: read-only on Windows first; implement in-memory class-2 locks only if needed |
| Home-grown HTTP parser bug = security hole | path escape / DoS / data loss | Pure parser, fuzz, limits, no XML parsing, strict path policy, QA review; no listener |
| Data loss in write mode | lost user documents | read-only default, guest-owned-only delete/overwrite, Trash, atomic writes, optional backups, clear consent text |
| Backpressure stall freezes the session | VDI unresponsive | bounded outbound queue + dedicated writer + close-client policy; optional-channel failure isolation |
| Tests hard to automate without a listener | low regression safety | pure codecs + engine unit tests + real-guest acceptance; sanitized captured fixtures |
| Scope creep toward full RFC 4918 | slips M9 and delays VDI work | this defer list; review gate before W6 |
| Ticket expiry forces always-link | one idle channel + parser exposed even if unused | document; optional app preference to skip; bounded per-message cap |

## Test plan

### Unit tests (`swift test`, Swift Testing, pure modules)

`SpiceWireTests`:
- `PortInit`: name + `opened = 0/1`, name_size including/excluding NUL (pin down U1), missing NUL →
  error, truncated payload, name_size 0, name_size larger than payload, huge name (bounded), non-UTF-8
  name bytes (treat as opaque/latin-1-ish; log private, don't crash).
- `PortEvent`: all three values, unknown value, truncated.
- `WebDAVMux`: encode/decode round-trip; frame split across 1-byte feeds (incremental); two frames in
  one message; coalesced EOF (`size 0`); oversized frame (>65535 impossible on wire but test encoder
  splitting of >64 KiB engine output); client IDs `0`, `Int64.max`, negative; garbage → typed error;
  pending-buffer cap; fuzz random bytes (no crash, bounded memory).

`WebDAVTests` (new target):
- Request parser: request line forms, HTTP/1.0 vs 1.1, header folding rejection, duplicate/
  conflicting `Content-Length`, `Transfer-Encoding: chunked` + `Content-Length` smuggling, huge
  header/line, NUL/CR/LF injection, absolute-form target, `Expect: 100-continue`, keep-alive/close,
  truncated body, pipelining cap.
- Path policy: traversal vectors (`..`, `%2e%2e`, `%2f`, `..%5c`, mixed case, double encoding, `\`,
  empty segments, trailing dot/space), symlink inside folder (never followed), symlinked root,
  sockets/fifos, name/path/depth limits, Unicode and case collisions.
- Read-only: OPTIONS/`DAV`/`Allow`; PROPFIND Depth 0/1 with XML escaping and href encoding, 403 for
  infinity, 5 000-entry cap; GET/HEAD content, size, ETag/Last-Modified, 404/405/501, file shrink
  mid-read, directory GET; no writes accepted.
- Write: PUT create/overwrite policy (guest-owned only by default), `If-Match`/`If-None-Match`,
  chunked upload, quota/413/507, free-space floor, atomic temp cleanup on cancel, MKCOL single-level,
  MOVE/COPY Destination validation (scheme/host/../symlinked parent), Overwrite F/T, DELETE policy
  (pre-existing denied, guest-created → Trash), provenance cap, concurrent same-path requests
  serialized, name limits, mtime/ETag after write.
- XML/property output: escaping of `& < > " '`, percent-encoded hrefs, non-ASCII names, date format.

`SpiceChannelsTests`:
- `WebDAVChannel` over `MemoryByteStream.pair()` (existing harness): PORT_INIT opened → data frame →
  observe `SPICE_MSGC_SPICEVMC_DATA=101` mux response; PORT_INIT unopened → no mux output until
  OPENED event; CLOSED/BREAK drops clients and emits state; data before init tolerated; malformed
  frame closes the channel (not the session); oversized message rejected; 9 clients → 9th closed;
  stalled output does not block the receive loop (bounded queue + client eviction); cancellation
  closes provider exactly once; EOF frame → engine told the client is gone.
- `SpiceKitTests`/session integration with the synthetic fixture pattern (`FileTransferLifecycleTests`
  style): fake channels list including type 10 → one webdav link attempted; failed link → session
  still connects and emits unavailable; set/revoke folder before the channel opens; revoke while
  serving closes clients; teardown releases provider and stream; no folder events after stop.

### Live integration / acceptance (sanitized evidence in docs, never commit tickets)

Proxmox VE (target version used for acceptance) VM with
`spice_enhancements: foldersharing=1`, Linux guest + `spice-webdavd`, `davfs2` (or gvfs
`dav://localhost:9843`), and a Windows 10/11 guest with `spice-webdavd` where available:

1. **Read-only mount**: guest lists the folder and reads a file created on the Mac; SHA-256 of a
   100 MiB file matches; Mac RSS stays bounded; `PUT` from guest → 403; no Mac file changes.
2. **Write enabled**: guest creates a file → appears on the Mac within ~1 s with matching SHA-256;
   overwrite of a pre-existing file is denied by default; with the overwrite policy enabled (if
   shipped) write is atomic and recoverable; guest-created delete goes to Trash; delete of a
   pre-existing file denied.
3. **Hot daemon**: connect with `spice-webdavd` stopped (UI shows waiting), start it in the guest →
   state becomes ready and the mount works without reconnecting; stop it → clients closed, session
   stays connected.
4. **No prerequisites**: Foldersharing off → no channel, UI unavailable, no behavior change;
   Foldersharing on but daemon missing → waiting state only.
5. **Revocation**: Choose Folder → Stop Sharing → guest access fails promptly; re-choose works;
   session end releases the scope (repeat start/stop 50× without leaks/warnings).
6. **Hostile/malformed**: tests through the unit harness and, where possible, a real guest client
   sending traversal, huge headers, slow requests, 10 connections: folder channel degrades only,
   VDI stays up.
7. **Reconnect**: network drop → reconnect → folder sharing is off and prompts to choose again; no
   stale access is resurrected.
8. **Windows**: read-only mount via WebClient works; write acceptance depends on the LOCK decision.
9. **TLS**: with `.vv` secure-channels unspecified/all the webdav channel links on the TLS port
   (verify in logs without printing host/ticket); plain-only session shows the unencrypted-folder
   notice.

### Manual checklist (paste into the PR / acceptance record)

- [ ] PVE VM option `spice_enhancements: foldersharing=1` is set by the admin (show `qm config`).
- [ ] Guest has `spice-webdavd` installed and running; `systemctl status spice-webdavd` (Linux) or
      the service/WebClient state (Windows) is recorded.
- [ ] Server channel list (debug log) contains exactly one `webdav` entry; `PORT_INIT` name is
      `org.spice-space.webdav.0`; `PORT_EVENT OPENED` is observed when the daemon starts.
- [ ] Mount works: `davfs2`/gvfs (Linux) and `WebClient` (Windows) can list the folder.
- [ ] Read-only default denies `PUT`, `MKCOL`, `DELETE`; no Mac file changes.
- [ ] Write mode creates a guest file on the Mac; overwrite/delete policy behaves as documented.
- [ ] Traversal/symlink probes return 403/404 and never expose files outside the root.
- [ ] Stop Sharing / window close / VDI end revoke access immediately; scope is released.
- [ ] Reconnect does not resurrect access; the UI asks the user again.
- [ ] No new entitlements/Info.plist changes in the diff; `swift test` and warning-free app build.
- [ ] Help text and `docs/CLIENT_CAPABILITIES.md` match observed behavior (no bidirectional claim
      before write is verified).
- [ ] Ticket, hostname, CA material, folder contents and paths are absent from fixtures, logs and the
      acceptance record.

### Acceptance criteria for M9

- [ ] `swift test` passes including all new tests; app builds with zero warnings.
- [ ] Entitlements/Info.plist diff empty; no new dependencies.
- [ ] With PVE foldersharing + Linux `spice-webdavd`, a mounted folder lists, reads and (write phase)
      writes; a guest-created file is visible on the Mac.
- [ ] Read-only default: guest `PUT`/`DELETE`/`MKCOL` are denied; no file outside the root is
      readable/writable via traversal or symlink (regression tests).
- [ ] No folder chosen → nothing is served; feature unavailable → no channel linked.
- [ ] Channel/engine failure never ends the VDI (session stays connected, UI explains).
- [ ] Folder access is released on stop/revoke/session end; reconnect does not resurrect it.
- [ ] Help/docs describe prerequisites and limitations; no bidirectional claim before write is
      verified; `docs/CLIENT_CAPABILITIES.md` updated with evidence.
- [ ] Manual checklist above signed off on the target PVE + guest versions.

## Open decisions

1. **Approve the scope change.** AGENTS.md §1 lists WebDAV/folder sharing as a non-goal ("design for
   them, don't build them"); implementation needs the maintainer to authorize milestone M9 and edit
   §1/§6/§11. This report assumes authorization for planning only.
2. **Ship read-only first or hold it?** Recommendation: implement W0-W5 as an internal/opt-in
   milestone; do not announce "shared folders" as a shipped feature until W6 write support exists,
   because read-only overlaps existing Mac→guest file sending.
3. **Write policy default.** Recommended: read-only by default; write enabled per session; no delete
   or overwrite of pre-existing files; guest-created deletions go to Trash. Alternative: full
   read/write after an explicit "I understand" confirmation (more useful, more data-loss risk).
4. **Folder persistence.** Session-only (recommended, no new entitlement, consistent with the
   Downloads watcher) vs adding `com.apple.security.files.bookmarks.app-scope` to remember the
   folder across launches/reconnects. Needs the maintainer's explicit entitlement decision.
5. **Windows write support.** Is Windows guest write in M9 scope? If yes, implement in-memory WebDAV
   class-2 `LOCK`/`UNLOCK` and test with `WebClient`; if no, document Windows as read-only.
6. **Writes before/after `CLIPBOARD_FILE_LIST`.** Recommendation: folder sharing (W6) first; C1 is a
   separate Mac→guest convenience that reuses the read-only server, not a prerequisite.
7. **Mirror/explicit-sync mode (option C).** Confirm it is out of scope for M9 and decide whether it
   is a documented future mode ("safe folder") or dropped.
8. **Minimum Proxmox/spice-server and guest versions.** Which PVE version and which `spice-webdavd`
   packages (Linux distros, Windows release) are supported/verified? This gates acceptance.
9. **Per-channel message cap.** Approve the small `ChannelConnection` change (per-type maximum
   message size, default unchanged) or accept checking only after the existing 128 MiB allocation.
10. **GUI entry point and naming.** Toolbar item "Shared Folder" with a read-only/write switch vs a
    Settings-level per-session preference; Help wording must distinguish client/server/guest
    availability (AGENTS §13).
11. **Logging of names/paths.** Confirm `.private`-only logging of filenames/paths, and whether a
    bounded diagnostic counter (files served/written, errors) may be shown in the UI.
12. **Optional skip-linking preference.** If some users never want folder sharing, should the session
    be able to avoid linking the channel (less surface) at the cost of not being able to enable it
    later in that session (ticket expiry)?
