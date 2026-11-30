# Folder sharing over SPICE WebDAV (M9)

This document describes the implemented folder-sharing feature: the SPICE `webdav`
port channel, the in-process HTTP/1.1 + WebDAV class-1 server, the filesystem
policy for the shared folder, and the app/session lifecycle around it. It records
security decisions and the remaining live-test gaps. Design history is in
[`docs/review/05-webdav.md`](review/05-webdav.md) (the implementation is stricter
than parts of that proposal; differences are called out below).

## Architecture

| Layer | Implementation |
|---|---|
| Link | `SPICE_CHANNEL_WEBDAV = 10` (`ChannelType.webdav`), linked at session start when the server lists it. Unknown `SPICE_CHANNEL_PORT` entries are never linked. No listening socket and no `com.apple.security.network.server`. |
| Port state | `SpiceWire/PortMessages.swift`: `PORT_INIT` (201) / `PORT_EVENT` (202), strict bounds and both plausible `name_size` readings. Receiving data also implies the port is open (spice-gtk behaviour). |
| Mux | `SpiceWire/WebDAVMux.swift`: `int64 client_id` + `uint16 size` + bytes, one frame per guest HTTP connection. The incremental decoder bounds its pending buffer. The local side splits engine output into multiple `SPICEVMC_DATA` messages; the guest concatenates them. |
| Channel | `SpiceChannels/WebDAVChannel.swift`: actor owning the mux decoder, per-folder engine, bounded outbound queue, writer task, timeout monitor and port state. A channel failure never ends the VDI session. |
| HTTP/WebDAV | `WebDAV/`: bounded request parser, per-client connection state machine, WebDAV methods, property XML, shared-directory provider. |
| Facade | `SpiceKit/FolderSharing.swift`: `setSharedFolder`/`clearSharedFolder`, `folderSharingEvents` stream, availability/state queries. |
| App | `App/Session/FolderShareController.swift` (security scope, folder picker, write consent), `FolderShareMenu.swift` (toolbar + Session menu), `SessionController`/`SessionWindowManager`/`SessionView`. |

`WebDAVServerCore` owns every guest connection and the `SharedDirectory` for one
session in a single actor, so request handling and filesystem mutations are
serialized. The root is opened once as a directory file descriptor; all paths are
resolved relative to it with `openat(..., O_NOFOLLOW)`.

## User-facing policy

- Folder sharing stays **off until the user chooses a folder** with `NSOpenPanel`.
- **Read-only by default.** `SharedFolderPolicy.readOnly` is the default in the
  public API and the controller starts with guest writes disabled.
- Guest writes require an explicit per-session toggle **and a confirmation** that
  names the folder and says the guest can create, overwrite and delete files.
  There is no auto-write mode and the choice is not persisted.
- When scope allows writes (`allowsGuestWrite`), the controller also enables
  overwriting existing files (`allowsOverwrite`); the confirmation text covers
  both. Read-only sessions reject `PUT`, `MKCOL`, `MOVE`, `COPY` and `DELETE`
  with 403 and advertise the reduced `Allow` set in `OPTIONS`.
- The **root collection is never deletable, movable or copyable**, and `PUT` to
  `/` is forbidden.
- DELETE removes pre-existing files only in write mode (explicit consent in the
  confirmation). The design document's earlier "guest-owned only + Trash" policy
  was superseded by this consent model; atomic temp files may remain after a
  crash as hidden `.name.spice-part-*` entries.
- The permission is **session-only**: no bookmarks, no UserDefaults path, no
  background access. Closing the window, stopping sharing or ending the session
  for good releases the security scope. An in-app reconnect hands the folder and
  its held scope to the replacement session (see below); app restart requires
  choosing the folder again.
- While shared, everything in the folder (including hidden files and subfolders)
  is readable by the guest. The menu help/notes say so and state the write policy.
- LOCK/UNLOCK/PROPPATCH are not implemented (DAV class 1). `OPTIONS` advertises
  `DAV: 1` and emits `MS-Author-Via: DAV`; Windows `WebClient` write support is
  not claimed because of its class-2 locking expectations.

## Filesystem security

- The root is canonicalized once (`resolvingSymlinksInPath`), must be a directory
  and is opened with `O_RDONLY | O_DIRECTORY`. Every component walk uses
  `O_NOFOLLOW | O_DIRECTORY`, so a symlink anywhere under the root is denied
  rather than followed. `lstat`/`fstatat(..., AT_SYMLINK_NOFOLLOW)` is used for
  metadata; symlinks and special files are never served, listed or copied.
- Request targets and `Destination` headers are percent-decoded **exactly once**.
  A decoded `/`, `\`, NUL, control byte, `.` or `..`, empty component, over-long
  name/path and over-deep path is rejected (400). Absolute-form request targets
  are accepted (RFC 7230 §5.3.2); absolute `http(s)` `Destination` URIs are
  accepted with the authority ignored (RFC 4918 §10.3, as gvfs and the Windows
  client send them) — non-HTTP schemes are rejected.
- `GET`/`HEAD` open the final path with `O_NOFOLLOW` and re-check `fstat` on the
  returned descriptor, so a rename/symlink swap between stat and open cannot
  follow out of the root. File content streams through bounded `pread` chunks
  and a short read aborts the guest connection instead of mislabelling a short
  body as success.
- `PUT` writes to a hidden temp file created with `O_CREAT | O_EXCL | O_NOFOLLOW`
  in the target directory and renames atomically; writes that must not replace an
  existing file use `renameatx_np(RENAME_EXCL)`, closing the check-then-use race.
- `COPY`/`MOVE` reject a resource onto itself (403, RFC 4918 §9.8.5/§9.9.2) and a
  destination inside the source (or containing it, for COPY overwrite) with 409.
  The check compares filesystem `(device, inode)` identities, not just path
  strings: APFS is normally case- and normalization-insensitive, so `/Dir` and
  `/dir` can be one directory and a component-only check would delete the source
  before copying.
- `COPY` validates the whole source tree against entry, byte, per-file and
  free-space limits **before** deleting an existing destination or creating
  anything, so an over-budget or no-space COPY cannot destroy the destination or
  leave uncounted partial files. (A mid-copy I/O error can still leave a partial
  tree; there is no rollback transaction.)
- `DELETE` pre-scans a tree against the entry/depth budget before unlinking
  anything; symlinks inside the tree are removed as links, never followed.
- `GET` supports a single byte range; multiple ranges or unsupported units are
  ignored (full response), a syntactically valid unsatisfiable range is 416. All
  range math is done in `Int64` and revalidated against the opened file size.
- The server never parses request XML (no DTD/entity surface); response XML and
  header values are escaped/sanitized, and `Content-Length`/`Connection` are
  generated by the serializer, never taken from request data.

## HTTP/1.1 framing policy

Deliberately conservative to keep request smuggling impossible on this stream:

- CRLF only (bare CR/LF, NUL and obs-fold rejected); request line 8 KiB, head
  16 KiB, 64 header fields, 8 KiB per value; Host required for HTTP/1.1 and
  duplicates rejected.
- Framing is one of: no body, one decimal `Content-Length` (duplicates rejected
  even when equal), or exactly one `Transfer-Encoding: chunked`. `CL` + `TE`
  together is rejected; an empty/ambiguous `Transfer-Encoding` value is an error
  rather than a silent fall-back (a peer that reads the body as chunked would
  otherwise see the body bytes as a pipelined request). `Expect` must be exactly
  `100-continue` for every `Expect` field.
- Chunk size ≤ absolute body cap and ≤ 16 hex digits; chunk extensions are
  ignored; trailers are length-bounded and must be syntactically valid fields,
  but trailer semantics are ignored. Chunk data must be followed by CRLF.
- Pipelining is answered in order; a request whose declared body is not consumed
  is answered and the connection closed, so no body boundary can be desynced.
  `Expect: 100-continue` is answered before reading a forwarded body.
- Responses are always `Content-Length`-sized; HEAD keeps the length and omits
  the body; 1xx/204 never carry one. Response headers cannot be injected by
  guest data.
- Idle keep-alive, incomplete request head, and an open request that makes no
  progress at all (stalled PUT body, guest stopped reading a large GET) are
  closed with 408/EOF after the configured deadlines, also when the guest is
  otherwise silent (the channel runs a periodic sweep).

## Limits (implemented constants)

| Limit | Value | Where |
|---|---|---|
| Request line / head / header count / header value | 8 KiB / 16 KiB / 64 / 8 KiB | `HTTPLimits` |
| Absolute request body cap | 1 GiB | `HTTPLimits.maxBodyBytes` |
| Chunk-size line / trailer bytes / unparsed input | 1 KiB / 8 KiB / 64 KiB | `HTTPLimits` |
| Concurrent guest HTTP connections | 8 | `WebDAVLimit.maxClients` |
| Path bytes / name bytes / depth | 1024 / 255 / 32 | `WebDAVLimit` |
| Guest-created entries per session | 2000 | `WebDAVLimit.maxEntries` |
| Per-file guest write | 512 MiB | `WebDAVLimit.maxFileWriteBytes` |
| Cumulative guest write (PUT + COPY) | 4 GiB | `WebDAVLimit.maxSessionWriteBytes` |
| Free-space floor | 256 MiB | `WebDAVLimit.freeSpaceReserveBytes` |
| PROPFIND Depth:1 entries | 5000 (over → 507) | `WebDAVLimit.maxPropfindEntries` |
| Ignored request-body bytes | 1 MiB | `WebDAVLimit.maxIgnoredBodyBytes` |
| Incoming `SPICEVMC_DATA` | 128 KiB | `WebDAVLimit.maxIncomingMessageBytes` |
| Engine output | 64 KiB chunk, 256 KiB per batch | `WebDAVLimit`/`HTTPConnection` |
| Mux pending buffer | 256 KiB | `WebDAVMuxDecoder` |
| Channel output queue | 384 KiB/client, 1 MiB/channel | `WebDAVChannel` |
| Idle keep-alive / request-head / no-progress deadline | 120 s / 30 s / 120 s | `WebDAVLimit`, `HTTPConnection` |
| Timeout sweep interval | 5 s | `WebDAVChannel` |

All limits are hard caps checked before allocating or mutating; the engine never
trusts a declared length for allocation.

## Methods and statuses

| Method | Behaviour |
|---|---|
| OPTIONS | 200, `DAV: 1`, `Allow`, `MS-Author-Via`, `Accept-Ranges`; `OPTIONS *` supported. |
| PROPFIND | Depth 0/1; missing or `infinity` → 403 with `DAV:propfind-finite-depth`; invalid → 400. Returns hrefs, display name, type, size, content type, ETag, Last-Modified, creation date. Request bodies are discarded (bounded), not parsed. |
| GET/HEAD | Files only (directories 405), one byte range, ETag/Last-Modified, streamed body. |
| PUT | Create/replace file; `If-Match`/`If-None-Match`; atomic temp+rename; quotas and free-space floor. 201 create / 204 replace. |
| MKCOL | Single level; 201, 405 if it exists, 409 if the parent is missing. |
| DELETE | Files and trees, never the root; bounded pre-scan. 204/404/403/507. |
| MOVE | Rename inside the root, `Overwrite: T/F`, no copy+delete fallback (cross-device 409). |
| COPY | Files and collections, Depth 0/1/infinity, bounded pre-scan, `Overwrite`, atomic files. |
| LOCK/UNLOCK/PROPPATCH, unknown methods | 405 with `Allow` (WebDAV class 1, RFC 4918 §10.1). |

## Guest prerequisites and compatibility

- Proxmox: VM **Spice Enhancements → Folder Sharing** enabled
  (`qm set <vmid> -spice_enhancements foldersharing=1`); the guest must run
  `spice-webdavd`.
- Proxmox one-button preparation: the wrench button on a VM in **Virtual Machines**
  reads the current configuration, shows the exact keys it will write
  (`spice_enhancements` with `foldersharing=1` while preserving existing
  sub-options, `vga: qxl` when the display is not SPICE, and `agent: 1` while
  preserving its other options), and requires confirmation before writing. A
  running VM is gracefully rebooted, a stopped VM is started and a paused VM is
  resumed; a paused VM may need a later restart before the hardware options take
  effect. Nothing is written when the VM is already configured. The token needs
  VM.Config.Options, VM.Config.HWType, VM.PowerMgmt and VM.GuestAgent.Audit on
  the VM (see [`PROXMOX.md`](PROXMOX.md) §3.2).
- After applying, the app shows copyable guest commands chosen from the QEMU guest
  agent's `get-osinfo`: Debian/Kali/Ubuntu (`apt`), RHEL/CentOS/Fedora/Rocky/Alma
  (`dnf`), SUSE (`zypper`), Arch (`pacman`), or Windows read-only guidance. If the
  agent does not answer (missing/disabled/no VM.GuestAgent.Audit), the app does not
  guess a distribution: it shows generic Linux steps and how to install and start
  the QEMU guest agent. The app never installs guest packages or runs guest
  commands itself.
- Linux: mount `dav://localhost:9843` with gvfs (GVfs DAV backend) or davfs2.
  gvfs sends absolute-URI `Destination` headers (accepted) and does not require
  class-2 locks for mounts; this combination is expected to work but has not yet
  been validated against a live guest.
- Windows: no LOCK support, so write support is not claimed; a read-only
  `WebClient` mount is unverified.
- The client never authenticates HTTP requests: the SPICE channel is the trust
  boundary. Guest-supplied Basic/Digest credentials are ignored.

## Session/app lifecycle

- `SpiceSession` links at most one webdav channel at session start (tickets are
  one-time). A folder selected before the channel is linked is remembered
  (`pending`) and applied when it appears.
- `FolderShareController` owns the folder choice and the security scope. Session
  calls are serialized in user-action order; a generation token prevents a stale
  completion from updating state or releasing a newer selection's scope.
- Events (`availability`, `state`, `clientCount`, `error`) are separate from
  `SessionEvent`, so folder-sharing failures never end the VDI session. A missing
  folder, missing guest daemon, port close, malformed mux data or a stalled guest
  affects only folder sharing.
- When the session ends, the controller stops listening but **keeps the selection
  and the held scope** so a reconnect attempt can adopt them
  (`handOffForReconnect`). Terminal ends (reconnect disabled/refused, attempts
  exhausted, cancel, window close, Metal unavailable) call
  `releaseAfterSessionEnd`/`stop`, which clears the engine and releases the scope
  exactly once. The toolbar/menu reports the channel state, not the selection, so
  a held folder is never shown as an active share.

## Tests and evidence

```bash
cd Packages/SpiceKit && swift test
xcodebuild -project SpiceClient.xcodeproj -scheme SpiceClient \
  -destination 'platform=macOS,arch=arm64' test
```

Coverage includes parser/framing fuzzing and smuggling cases, path traversal and
symlink escapes, read-only/write policy, ranges, PROPFIND caps, PUT temp/atomic
behaviour, quota and free-space budget pre-checks, COPY/MOVE source-destination
relations (including case-insensitive aliases where the volume supports them),
mux framing, port state machine, backpressure/eviction, timeout sweeps (injected
clock), and the controller state machine with a fake session and scope ledger.
UI screenshots are disabled in this repository.

Current evidence (2026-11-30, macOS 27.2 / Xcode 27.2 toolchain): `swift test`
passes **814 tests in 12 package test runs** (0 failures); `xcodebuild test`
passes **292 hosted Swift Testing tests in 36 suites** plus **4 UI XCTest tests**
(0 failures).

## Known gaps / live-test checklist

Not claimed as live-tested yet; these need a Proxmox VM with `spice-webdavd`:

- gvfs: mount, browse, read, create, edit, rename (MOVE), copy, delete, and
  overwrite with the write toggle on; verify `Destination` absolute-URI handling.
- davfs2: mount, read/write, options; confirm its `Destination` form.
- Windows `WebClient`: read-only mount smoke test; class-2 locking remains
  unimplemented, so writes are not supported.
- Folder revoked while the guest writes; session reconnect during a transfer;
  daemon restart (PORT_EVENT) mid-read; huge file + range reads; disk-full
  behaviour (free-space floor) and cleanup of `.spice-part-*` temp files.
- No `fsync`/durability guarantee beyond atomic rename; a machine crash may lose
  the most recent file contents even though the name appears (same as many
  WebDAV servers).
- PROPFIND bodies are ignored (all standard properties are returned with 200);
  servers that expect 404 propstat entries for unsupported named properties may
  see them as provided. Depth:infinity is refused rather than partially served.
- A COPY that fails mid-way on an I/O error (not a budget error) can leave a
  partial destination tree; budget/space failures are rejected up front.
- The 256 MiB free-space floor is a product choice, not a hard disk-quota
  guarantee; a malicious guest with write consent can consume space down to it.
