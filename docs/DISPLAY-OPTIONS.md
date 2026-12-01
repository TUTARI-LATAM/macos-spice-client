# Proxmox display types, performance and Cmd+C/V

This document answers a product question rather than a protocol one: Proxmox VE
offers several display adapters, but they do **not** all use the same remote
console protocol. The macOS client speaks **SPICE** and, since the VNC backend
landed, **native VNC/RFB** for the VNC-backed displays; the adapter and the
protocol are separate choices.

## The short answer

| Display in Proxmox | Config value | Remote protocol used by Proxmox | Clipboard / Cmd+C/V with this client | USB, audio, multi-monitor, dynamic resize | Best use |
|---|---|---|---|---|---|
| **SPICE** | `qxl`, `qxl2`…`qxl4` | **SPICE** (QXL paravirtual display) | **Yes** via `spice-vdagent`; ⌘C/⌘V→Ctrl mapping supported | Yes (channels/guest tools permitting) | **Default for remote management** |
| **VirtIO-GPU** | `virtio` | Usually **VNC** for the Proxmox web console; some QEMU/Proxmox builds can expose SPICE as well — test on your version | **Native VNC console** (VNC recommended): ⌘C/⌘V→Ctrl mapping supported; text clipboard needs Proxmox `clipboard=vnc` + spice-vdagent | VNC: no audio/USB/smartcard/folder sharing/resize; SPICE: as above if available | Guest 2D performance / modern Linux driver experiments |
| **VirtIO-GPU + 3D (VirGL)** | `virtio-gl` | Usually VNC; 3D is rendered **inside the guest/host**, not streamed as 3D | **Native VNC console** (VNC recommended), same limits as VirtIO-GPU | VNC: no audio/USB/smartcard/folder sharing/resize; 3D is not carried by the console | Guest 3D workloads with local display or a separate streaming stack |
| **VMware compatible** | `vmware` | VNC | **Native VNC console** (VNC recommended); text clipboard needs `clipboard=vnc` + spice-vdagent | No audio/USB/smartcard/resize | Legacy guest compatibility only; not a performance win |
| **Standard VGA** | `std` | VNC | **Native VNC console** (VNC recommended); text clipboard needs `clipboard=vnc` + spice-vdagent | No audio/USB/smartcard/resize | Compatibility fallback |
| **Serial terminal** | `serial0`…`serial3` | Web serial console | No | No | Text-only/headless installs |

**QXL/SPICE remains the right default** for a remote-management product: it is
the only display in this table that gives this client clipboard, USB
redirection, audio, smart-card, folder sharing and multi-monitor support.
VirtIO-GPU/VirGL are guest GPU choices, not a faster replacement for the remote
protocol. The VNC console is an **additional** backend: it makes VirtIO-GPU,
standard VGA, Cirrus and VMware-compatible VMs reachable from the same Virtual
Machines window, and gives QXL VMs a fallback/comparison console. Details and
limits are in [VNC.md](VNC.md).

## Why VirtIO-GPU is not automatically faster remotely

- VirtIO-GPU is a paravirtualized **guest** graphics device. It reduces guest
  driver overhead and can provide better 2D/3D acceleration inside the VM.
- The Proxmox **web console** for VirtIO-GPU/VirGL is normally **VNC**. A
  native client must implement RFB/VNC, and VNC does not carry SPICE audio, USB,
  smart-card or the same clipboard/agent model.
- VirGL offloads OpenGL to the host GPU. The result is still a 2D framebuffer
  delivered by the remote console; the 3D scene is not transmitted as 3D.
- For GPU-heavy workloads, the reasonable remote options are guest-side RDP,
  a dedicated streaming stack, or PCI/vGPU passthrough with a local display —
  not the Proxmox console.

## Safe experiment: VirtIO-GPU with SPICE

On **your** Proxmox version, decide empirically. First save the current config:

```bash
qm config 100 > /root/vm100-qxl.txt
```

Then try VirtIO-GPU (keep the existing Spice Enhancements):

```bash
qm set 100 -vga virtio
qm shutdown 100
qm start 100
```

Connect with the macOS client through **SPICE**. Check:

- Does the SPICE console open (not a black screen / VNC fallback)?
- Does the pointer become seamless (spice-vdagent connected)?
- Does Cmd+C/V work?
- Does dynamic resize and multi-monitor still work?
- Is window dragging measurably faster?

If SPICE is not offered or features regress, roll back:

```bash
qm set 100 -vga qxl
qm shutdown 100
qm start 100
```

Do not add `clipboard=vnc` while testing SPICE; that replaces the SPICE
clipboard with the VNC clipboard. For the native VNC console, `vga: <type>,clipboard=vnc`
is the Proxmox side of the VNC clipboard: QEMU's qemu-vdagent implementation
replaces the SPICE clipboard for that VM, and the guest still needs the SPICE
guest tools / `spice-vdagent`. Without them, VNC keyboard/mouse/display work but
clipboard does not.

## Cmd+C / Cmd+V by display choice

- **QXL/SPICE:** press ⌘C/⌘V on the Mac. Enable
  **Clipboard → Send ⌘C/⌘V as Ctrl+C/V for this guest** in the session menu.
  The guest receives Ctrl+C/V; you do not press Control. Requirements:
  `spice-vdagent` in the guest and clipboard sharing enabled.
- **VirtIO-GPU with SPICE:** same as above if SPICE is actually offered.
- **VirtIO-GPU/VirGL with VNC:** open **Console → Open VNC Console** in the app.
  ⌘C/⌘V are sent as the guest's Ctrl chords in the VNC window too. Text clipboard
  between Mac and guest additionally needs Proxmox `vga: <type>,clipboard=vnc`
  (QEMU's qemu-vdagent) and the SPICE guest tools / `spice-vdagent` in the guest;
  see [VNC.md](VNC.md). Audio, USB, smartcard and folder sharing are not available
  over VNC.
- **VMware compatible / std / Cirrus:** same VNC path and limits.

`agent: 1` is the **QEMU guest agent**, not `spice-vdagent`. In a SPICE session,
clipboard and seamless pointer use `spice-vdagent`:

```bash
sudo apt install -y spice-vdagent
sudo systemctl enable --now spice-vdagentd
```

## Performance checklist before changing the adapter

If only **input/window dragging** lags while the Proxmox noVNC console is fine:

1. Confirm `spice-vdagentd` is running and the app's Clipboard menu says
   **SPICE guest agent: connected**. Without it the pointer falls back to
   captured/relative mode and feels slower.
2. Disable Retina/HiDPI and lower the guest resolution.
3. Try **Spice Enhancements → Video streaming: all** for video-heavy guests:
   `qm set 100 -spice_enhancements foldersharing=1,videostreaming=all`.
4. Measure RTT/loss from the Mac to the Proxmox node.
5. Compare the same VM with `vga: qxl` and `vga: virtio` under the same network
   and resolution; measure, do not assume.
6. QXL needs enough display memory at high resolution. Proxmox defaults are
   often enough for 1080p; 4K/multi-monitor may need more (`qm set 100 -vga
   qxl,memory=128`).

## Native VNC backend (implemented, MVP)

The app now has a native RFB/VNC console wired into the Virtual Machines window
(display icon menu → **Open VNC Console**):

- Proxmox `POST …/vncproxy` (`websocket=1`) supplies the one-time ticket, the
  QEMU VNC port and (PVE 8+) the VNC password; the app opens
  `wss://{api-host}:{api-port}/api2/json/nodes/{node}/qemu/{vmid}/vncwebsocket`
  with the same `PVEAPIToken` header and the **same TLS trust** as the REST API
  (macOS trust or the learned cluster CA, hostname checked, or a pinned leaf
  fingerprint — never a weaker path, never `ws`).
- RFB 3.3/3.7/3.8 with VNC Authentication, Raw/CopyRect display, DesktopSize,
  pointer/keyboard and the Extended Clipboard extension (text only).
- ⌘C/⌘V/⌘X are sent as the guest's Ctrl chords; other Command chords behave like
  the SPICE window (reserved app shortcuts stay local). Pointer positions are
  converted with aspect-fit letterboxing.
- The window has a per-window text clipboard toggle + status (default from
  Settings › General), Reconnect (fresh ticket) and Close. Clipboard is only read
  while the VNC window is key; there is no background monitoring.
- Session window closing closes the RFB connection.

**Limits:** no audio, USB, smartcard, folder sharing, file transfer, image
clipboard or guest resize over VNC; one framebuffer/one window (no multi-monitor);
text clipboard requires Proxmox `clipboard=vnc` (QEMU qemu-vdagent) and
`spice-vdagent` in the guest; only Raw/CopyRect encodings are requested;
no TLS-in-RFB (TLS is the `wss` transport). QXL/SPICE remains the default for a
SPICE-capable VM; VNC is recommended for `virtio`, `virtio-gl`, `std`, `cirrus`
and `vmware` displays.

Implementation and manual test instructions: [VNC.md](VNC.md).

## References

- [Proxmox VE QEMU display documentation](https://pve.proxmox.com/pve-docs/chapter-qm.html#qm_display)
- [Proxmox VE SPICE wiki](https://pve.proxmox.com/wiki/SPICE)
- [QEMU VNC clipboard (`clipboard=vnc`)](https://pve.proxmox.com/pve-docs/chapter-qm.html#qm_display)
- [Proxmox VNC WebSocket overview (native client requirement)](https://pkg.go.dev/github.com/donaldgifford/proxmox-go-sdk@v0.9.0/proxmox/console)
