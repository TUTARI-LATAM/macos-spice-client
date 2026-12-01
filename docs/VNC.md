# Native VNC console (MVP)

This document describes the native RFB/VNC console backend, its Proxmox transport, how to
test it against a real Proxmox VE server, and the known limits. It complements
[Proxmox display types, performance and Cmd+C/V](DISPLAY-OPTIONS.md).

**Status:** implemented and covered by automated tests; live acceptance against a Proxmox
VE server with a VNC-configured guest is still required. The backend is an additional
console, not a replacement for SPICE: QXL/SPICE remains the default for the features this
client can only get from SPICE (audio, USB, smartcard, folder sharing, image clipboard,
dynamic resize).

## Why

Proxmox offers several display adapters. QXL/SPICE is the only one this client could reach
before; VirtIO-GPU/VirGL, standard VGA, Cirrus and VMware-compatible displays are served by
Proxmox as VNC consoles. The native VNC backend lets the app manage those VMs from the same
Virtual Machines window (and gives a comparison/fallback console for QXL VMs).

## Architecture

```text
Virtual Machines window
└── Console ▸ Open VNC Console            (ProxmoxStore.openVNCConsole)
    ├── GET /nodes/{node}/qemu/{vmid}/config   (best effort: display + warnings)
    ├── start/resume the VM if needed          (same power path as SPICE Connect)
    └── VNCWindowController
        ├── VNCConsoleModel (connection, input queue, clipboard gating)
        ├── VNCView (Core Graphics framebuffer, mouse/keyboard)
        └── ProxmoxVNCConsoleConnector
            ├── POST /nodes/{node}/qemu/{vmid}/vncproxy  websocket=1
            └── wss://{api-host}:{api-port}/api2/json/nodes/{node}/qemu/{vmid}/vncwebsocket
                  ?port={vnc-port}&vncticket={percent-encoded ticket}
```

- **Package `VNC`** (`Packages/SpiceKit/Sources/VNC`) is the transport-agnostic RFB 3.3/3.7/3.8
  core: handshake, VNC Authentication, Raw/CopyRect display, DesktopSize, pointer/keyboard
  and the Extended Clipboard extension (with a legacy Latin-1 fallback). It bounds the
  framebuffer (≤ 16384 px side, 256 MiB), clipboard text (1 MiB) and its event queue.
- **`ProxmoxVNCProxy`** models the `vncproxy` response: `port` (5900–5999), `ticket`,
  optional `password`, `cert`, `user`. `ticket` and `password` are secrets: no logging,
  no persistence, and `description`/`debugDescription` redact them.
- **`VNCWebSocketStream`** (`Packages/SpiceKit/Sources/Proxmox`) conforms to `VNCByteStream`
  and wraps a `URLSessionWebSocketTask`:
  - a WebSocket binary frame may carry a partial RFB message or several messages, so bytes
    are buffered and `readExactly(_:)` returns exactly the requested count;
  - a single frame is limited to 64 MiB and buffered bytes are bounded before reading;
  - RFB client messages are sent as one binary frame each;
  - `close()` cancels the task and unblocks a pending read with `VNCStreamError.closed`.
- **TLS:** the WebSocket task is created from the **same `URLSession`** as the REST client,
  so the upgrade is validated by the same `TrustDelegate` (macOS trust or the cluster CA
  learned from a `.vv` from that host, hostname checked, or an explicitly pinned SHA-256
  leaf fingerprint). There is no second/weaker trust path and no verify-disabled option.

## Authentication and WebSocket caveats

- **API token:** `Authorization: PVEAPIToken=user@realm!name=secret` — the same header the
  REST client uses. The token needs **VM.Console** (and VM.Audit / VM.PowerMgmt for the
  config read and starting the VM from the list). If the token cannot open a VNC console,
  Proxmox answers `403`; the app shows the permission message.
- **Ticket:** the one-time `ticket` from `vncproxy` is sent only as the `vncticket` query
  parameter, percent-encoded once (unreserved characters only, like Proxmox's own
  `encodeURIComponent`). The QEMU VNC port is the `port` query parameter; the URL authority
  is the **API** host and port (normally 8006), not the VNC port.
- **Password:** VNC Authentication uses the `password` field when Proxmox returns it
  (PVE 8+). Older Proxmox versions put it in the ticket prefix before the first `:`; that
  legacy fallback is implemented. Neither value is ever logged.
- **Cookies:** the app authenticates the upgrade with the token header only. Proxmox also
  accepts a `PVEAuthCookie` for browser sessions, but this client does not depend on
  cookies: it uses `URLSessionConfiguration.ephemeral` with no cookie storage.
- **No downgrade:** the URL is always `wss` (TLS). Plain `ws` is never used. There is no
  user setting to skip certificate verification.
- **Ticket lifetime:** a `vncproxy` ticket is short-lived. The connector fetches a fresh
  one on every connect/reconnect; the VM list also reads the config before opening the
  window. Reconnect after the window has ended uses a new ticket.

## Using it

1. Add the Proxmox server under **Settings › Proxmox** with an API token that has
   **VM.Audit**, **VM.PowerMgmt** and **VM.Console** on the target VMs.
2. Open **Virtual Machines** (⌘0) and pick a row. The display icon menu offers
   **Open SPICE Console** and **Open VNC Console**. The recommended backend follows the
   VM's display:
   - `qxl`/`qxl2…4` → SPICE recommended, VNC available (useful as a fallback/comparison);
   - `virtio`, `virtio-gl`, `std`, `cirrus`, `vmware` → VNC recommended;
   - unknown/not readable → both available, no recommendation.
3. The VNC window has the VM name, endpoint, a **Clipboard** menu with a per-window
   on/off toggle and status, **Reconnect**, and **Close**.

The VNC window is a separate window per console. Closing it closes the RFB session and
stops clipboard polling; it never shuts down or changes the guest.

## Keyboard, mouse and clipboard

- **Pointer:** absolute RFB positions converted from the window with aspect-fit letterboxing
  and clamped to the guest surface. Left/middle/right buttons, wheel up/down (RFB buttons
  4/5), and Back/Forward (buttons 8/9) are mapped; horizontal wheel is not sent.
- **Keyboard:** `NSEvent.keyCode`/`characters` → X11 keysym through `VNCKeyMapping`;
  modifiers map to X11 modifier keysyms. Key repeat is sent as repeated down events, as RFB
  specifies. ⌘Q/⌘W/⌘H/⌘Tab/⌘Space and the Help shortcut stay local; other Command chords
  are forwarded as Super when **Send Command to the guest** is enabled.
- **⌘C/⌘V/⌘X** become the guest's **Ctrl+C/V/X** (the Command chord is never sent). This
  matches the SPICE path and needs no guest setup beyond the VNC clipboard prerequisites below.
- **Clipboard:** text only, both directions. The Mac pasteboard is read only while the VNC
  window is key and sharing is on (polled about every 500 ms), and guest text is written
  only while the window is key. Echo loops are suppressed on both sides. The per-window
  toggle starts from **Settings › General › Share the clipboard**, and turning it off stops
  reading/writing immediately. Images, files and rich text are not part of this MVP.
- **Proxmox/guest requirement for the VNC clipboard:** in Proxmox, enable the VNC
  clipboard for the VM with `vga: <display>,clipboard=vnc`
  (`qm set <vmid> -vga <display>,clipboard=vnc`). Proxmox then runs QEMU's
  `qemu-vdagent` implementation and replaces the SPICE clipboard with the VNC one; the
  guest still needs the **SPICE guest tools / `spice-vdagent`**, exactly as for the web
  noVNC clipboard. Without `clipboard=vnc` (or without the guest agent) VNC
  keyboard/mouse/display still work, but clipboard does not. Because `clipboard=vnc`
  replaces the SPICE clipboard, do not enable it if you also need the SPICE clipboard in
  the same VM (Proxmox cannot use the same virtio-serial port twice). This is a
  server/guest prerequisite, not an app setting.
- **Text-only:** the RFB Extended Clipboard text format is used; no images/RTF/HTML.

## What VNC does not provide here

- No audio, USB redirection, smartcard passthrough or WebDAV folder sharing over VNC.
- No guest resize request: the window scales the framebuffer (aspect-fit). The guest
  resolution changes only inside the guest (DesktopSize updates are handled and re-render).
- No multiple monitors: one RFB framebuffer in one window.
- No image clipboard, no file transfer.
- Only Raw and CopyRect encodings are requested/decoded; a server that insists on another
  encoding ends the session with a clear error. (Proxmox/QEMU VNC offers Raw.)
- No SASL/VeNCrypt or TLS-in-RFB: TLS is provided by `wss`; VNC Authentication (type 2) is
  the only RFB auth implemented (plus security type None).

## Testing against Proxmox VE

Automated tests need no server:

```bash
cd Packages/SpiceKit
swift test --filter ProxmoxVNCConsoleTests   # proxy parsing, URL/auth, stream buffering
xcodebuild -project ../SpiceClient.xcodeproj -scheme SpiceClient \
  -destination 'platform=macOS,arch=arm64' test -only-testing:SpiceClientTests/VNCConsoleTests
```

Manual acceptance against a real deployment:

1. Prepare a VM whose display is VNC-backed (for example `vga: virtio` or `vga: std`) with
   a Linux/Windows guest. For clipboard, set `vga: <display>,clipboard=vnc` and install
   `spice-vdagent` (SPICE guest tools) in the guest; note this replaces the SPICE
   clipboard for that VM.
2. Give the API token VM.Audit, VM.PowerMgmt and VM.Console.
3. In **Virtual Machines**, open the row's display menu → **Open VNC Console**. The window
   should show the guest; the toolbar shows `host:8006 · VNC <vmid>`.
4. Check display, pointer position/clicks, wheel, typing, ⌘C/⌘V → guest Ctrl chords.
5. With clipboard sharing on and the window key, copy text on the Mac and paste it in the
   guest; copy in the guest and paste on the Mac. Toggle the menu off and confirm neither
   direction updates.
6. Resize the window: the guest image scales; if the guest changes resolution, the image
   re-renders at the new size.
7. Stop the VM (or kill the WebSocket path) and press **Reconnect**: a fresh ticket is
   fetched; a stopped VM shows the Proxmox error.
8. Check the logs: no ticket/password must appear.

## Security notes

- Tickets/passwords live only in memory (the proxy value and the VNC configuration for the
  session lifetime). They are excluded from `description`/`debugDescription`, never logged
  and never written to disk.
- The WebSocket uses the API's TLS trust (`TrustDelegate`), including the learned cluster CA
  and hostname checking, or an explicitly pinned leaf fingerprint. Never `ws`, never
  verification disabled.
- The RFB core bounds framebuffer dimensions/bytes (16384 px, 256 MiB), raw chunks, event
  queue and clipboard text (1 MiB); the WebSocket stream bounds frames (64 MiB) and
  buffered bytes (64 MiB).
- Closing the window closes the session and stops pasteboard polling. The app never
  monitors the pasteboard in the background.

## References

- [Proxmox VE QEMU/KVM: display and VNC clipboard](https://pve.proxmox.com/pve-docs/chapter-qm.html#qm_virtual_machines_settings)
- [Proxmox VE SPICE wiki](https://pve.proxmox.com/wiki/SPICE)
- RFB protocol specification (VNC), [Extended Clipboard pseudo-encoding](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst)
