# Proxmox display types, performance and Cmd+C/V

This document answers a product question rather than a protocol one: Proxmox VE
offers several display adapters, but they do **not** all use the same remote
console protocol. The macOS client currently speaks **SPICE**; the adapter and
the protocol are separate choices.

## The short answer

| Display in Proxmox | Config value | Remote protocol used by Proxmox | Clipboard / Cmd+C/V with this client | USB, audio, multi-monitor, dynamic resize | Best use |
|---|---|---|---|---|---|
| **SPICE** | `qxl`, `qxl2`…`qxl4` | **SPICE** (QXL paravirtual display) | **Yes** via `spice-vdagent`; ⌘C/⌘V→Ctrl mapping supported | Yes (channels/guest tools permitting) | **Default for remote management** |
| **VirtIO-GPU** | `virtio` | Usually **VNC** for the Proxmox web console; some QEMU/Proxmox builds can expose SPICE as well — test on your version | Only with SPICE; VNC clipboard needs a native VNC client (not implemented) | VNC: no audio/USB/smartcard; SPICE: as above if available | Guest 2D performance / modern Linux driver experiments |
| **VirtIO-GPU + 3D (VirGL)** | `virtio-gl` | Usually VNC; 3D is rendered **inside the guest/host**, not streamed as 3D | Same as VirtIO-GPU | Remote console does not carry 3D; local display/streaming needed for 3D | Guest 3D workloads with local display or a separate streaming stack |
| **VMware compatible** | `vmware` | VNC | No native support in this client | No | Legacy guest compatibility only; not a performance win |
| **Standard VGA** | `std` | VNC | No native support | No | Compatibility fallback |
| **Serial terminal** | `serial0`…`serial3` | Web serial console | No | No | Text-only/headless installs |

**QXL/SPICE remains the right default** for a remote-management product: it is
the only display in this table that gives this client clipboard, USB
redirection, audio, smart-card and multi-monitor support. VirtIO-GPU/VirGL are
guest GPU choices, not a faster replacement for the remote protocol.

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
clipboard with the VNC clipboard. If you want the Proxmox noVNC panel
clipboard, the setting is `vga: <type>,clipboard=vnc`, and the guest still needs
`spice-vdagent`; this client does not implement VNC clipboard.

## Cmd+C / Cmd+V by display choice

- **QXL/SPICE:** press ⌘C/⌘V on the Mac. Enable
  **Clipboard → Send ⌘C/⌘V as Ctrl+C/V for this guest** in the session menu.
  The guest receives Ctrl+C/V; you do not press Control. Requirements:
  `spice-vdagent` in the guest and clipboard sharing enabled.
- **VirtIO-GPU with SPICE:** same as above if SPICE is actually offered.
- **VirtIO-GPU/VirGL with VNC:** this client cannot attach, so Cmd+C/V has no
  native path. Proxmox noVNC has a browser clipboard, but that is the web UI,
  not this app.
- **VMware compatible / std:** VNC only; same limitation.

`agent: 1` is the **QEMU guest agent**, not `spice-vdagent`. Clipboard and
seamless pointer use `spice-vdagent`:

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

## If we add native VNC (project expansion)

To become a Proxmox console hub rather than a SPICE-only client, the next
architectural step is a **console protocol abstraction**:

```text
ConsoleSession
├── SpiceConsoleSession   (existing)
├── VNCConsoleSession     (RFB over Proxmox vncwebsocket)
├── SerialConsoleSession  (existing web serial or SSH later)
└── RDPConsoleSession     (future; Windows guests)
```

VNC work would include: Proxmox `vncproxy` → `vncwebsocket` ticket/port,
RFB handshake/security, Raw/CopyRect/Tight/ZRLE decoders, pointer/key events,
QEMU VNC clipboard (`qemu-vdagent` + ExtendedClipboard), and a capability model
that hides audio/USB/smart-card when VNC is active. It would not make VNC a
SPICE replacement; it would let the app manage VMs that are configured for
VirtIO-GPU/VirGL where SPICE is not available. This is a separate milestone and
should not be mixed into the current SPICE path.

## References

- [Proxmox VE QEMU display documentation](https://pve.proxmox.com/pve-docs/chapter-qm.html#qm_display)
- [Proxmox VE SPICE wiki](https://pve.proxmox.com/wiki/SPICE)
- [QEMU VNC clipboard (`clipboard=vnc`)](https://pve.proxmox.com/pve-docs/chapter-qm.html#qm_display)
- [Proxmox VNC WebSocket overview (native client requirement)](https://pkg.go.dev/github.com/donaldgifford/proxmox-go-sdk@v0.9.0/proxmox/console)
