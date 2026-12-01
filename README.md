<p align="center">
  <img src="docs/icon.png" width="128" height="128" alt="MacOS Spice Client icon">
</p>

<h1 align="center">MacOS Spice Client</h1>

<p align="center">
  A native macOS client for SPICE and VNC virtual machine consoles: Proxmox VE, QEMU/libvirt and oVirt.
</p>

---

MacOS Spice Client opens the virt-viewer connection files (`.vv`) that Proxmox and other
virtualization platforms hand out and shows the virtual machine in a fast, native Mac
window. SPICE, and the RFB/VNC console for displays that are not SPICE-backed, are
implemented from scratch in Swift; the SPICE screen is drawn with Metal, and the app runs
fully sandboxed.

## Features

**Connecting**
- Opens `.vv` files directly — double-click the file your browser downloads after clicking
  **SPICE** in Proxmox, or drop it on the app.
- **Virtual Machines** window (⌘0): browse the VMs of your Proxmox servers and connect,
  start, shut down, reboot, pause or stop them, without downloading a file.
- **Native VNC console** for every VM from the row's display menu, with SPICE or VNC marked
  as recommended from the VM's display adapter (VNC for VirtIO-GPU/VirGL, standard VGA,
  Cirrus and VMware-compatible displays; SPICE for QXL, with VNC still available as a
  fallback). The VNC window has its own clipboard toggle, Reconnect and Close; VNC text
  clipboard needs Proxmox `vga: <display>,clipboard=vnc` plus `spice-vdagent` in the guest.
- **Power menu** in every Proxmox session window.
- **Prepare a VM for folder sharing** with one button in Virtual Machines: the app writes
  the Proxmox configuration (Spice Enhancements folder sharing, QXL/SPICE display, guest
  agent), performs a full stop/start so QEMU reloads it, and then shows the exact guest
  commands for the detected OS.
- **Download helper**: optionally watch a chosen browser download folder and open new
  `.vv` files automatically while the app runs.
- **Automatic reconnect** after network drops or sleep, in the same window — shared
  devices, the mounted disc image and the microphone come back on their own.

**Display**
- Metal rendering with Retina support; the guest resolution follows the window size
  automatically when the window is resized or moved to another monitor. A manual
  **Session → Resize Guest to Window** fallback is available.
- Hardware video decoding (H.264 and H.265 via VideoToolbox) when the server streams video.
- All SPICE image formats: QUIC, LZ, GLZ, LZ4, JPEG and MJPEG.
- Multiple monitors (up to four), each in its own window, with full-screen support.
- Optional Retina resolution (one guest pixel per screen pixel).

**Input**
- Full keyboard support with the ⌘ key sent as the Windows key (⌘Q, ⌘Tab and friends stay
  with macOS), Caps Lock sync and Ctrl+Alt+Del.
- Seamless pointer with the guest agent, or a captured pointer for guests without one.
- **Right Command** releases a captured pointer and every held key in all sessions; the
  Session menu and the session quick-actions toolbar also expose it.
- Hotkeys from the connection file (full screen, release cursor, secure attention).

**Sharing with the virtual machine**
- **Clipboard**: text and images in both directions. Sharing is **on by default** for new
  installs, with a first-launch notice and an immediate opt-out in Settings, the session
  toolbar, or the notice itself. Plain ⌘C/⌘V/⌘X are sent as the guest's Ctrl chords by
  default, so ⌘V pastes in Windows/Linux guests (Cmd+V only in a macOS guest); the mapping
  can be disabled in Settings.
- **Files & Folders**: the session toolbar’s **Files & Folders…** menu has both **Send
  Files…** and the WebDAV **Share Folder…** controls, so folder sharing is discoverable
  next to file transfer. Drag files onto the VM to copy them into it. The SPICE
  file-transfer protocol has no destination path: the guest agent saves into its own
  configured folder (Windows: the user's Desktop; Linux: configured Desktop/Downloads).
- **Folder sharing (WebDAV)**: share a folder you choose with the guest as a mounted
  WebDAV drive, with no listening socket and no extra entitlement. Read-only by default;
  an explicit per-session **Allow Guest to Write** toggle permits the guest to create,
  overwrite and delete files in that folder. Requires Proxmox **Spice Enhancements →
  Folder Sharing** and the guest `spice-webdavd` package.
- **Sound**: guest audio plays on the Mac with low latency; the microphone can be switched
  on per session (it is always off until you allow it).
- **USB devices**: redirect devices plugged into the Mac to the VM.
- **Disc images**: insert up to two `.iso`/`.img` images as USB CD/DVD drives. The app
  validates ISO 9660/UDF content and refuses `.dmg` files, which are not CD-ROM images.
- **Smartcards and security keys**: share a smartcard or a YubiKey's PIV function with the
  VM — it appears there as a standard USB smartcard reader.

**Security**
- TLS with the connection file's CA as the only trust anchor and host-subject checking;
  secure channels are never downgraded, and unencrypted connections need your confirmation.
- The native VNC console upgrades over `wss` with the same API token and the same TLS trust
  as the Proxmox REST API (cluster CA/hostname check or pinned leaf fingerprint); there is
  no weaker or verification-disabled path.
- One-time tickets stay in memory only and are wiped after use.
- Proxmox API tokens are stored in the Keychain.
- App Sandbox and Hardened Runtime; clipboard sharing is on by default with a prominent
  notice and one-click off switch; USB, smartcard and microphone sharing stay opt-in.
- Folder sharing is session-only, read-only by default and served in-process without a
  listening TCP port. The app never follows symlinks out of the chosen folder, bounds
  traversal/quotas, and releases the security-scoped permission when sharing stops.

## Installation

Requires **macOS 26 Tahoe** or later, on Apple silicon or Intel.

> **Fork identity (follow-up decision).** This fork still ships the upstream bundle identifier
> `com.pawelwiecaszek.spiceclient`, the matching imported `.vv` UTI and the Proxmox Keychain
> service. Changing them is a deliberate migration (sandbox container, stored API token and
> `.vv` handling all move), so it is tracked separately in
> [docs/PROXMOX.md](docs/PROXMOX.md) §5 instead of being mixed into the distribution fix.

### Homebrew

> **No fork release yet.** `TUTARI-LATAM/macos-spice-client` has no published DMG at the moment,
> so the commands below fail until the first stable release is tagged. Until then, use
> [Build from source](#build-from-source).

```bash
brew tap TUTARI-LATAM/macos-spice-client https://github.com/TUTARI-LATAM/macos-spice-client
brew install --cask macos-spice-client
```

Update with `brew upgrade --cask macos-spice-client`.

### Download

Download the latest `.dmg` from [Releases](https://github.com/TUTARI-LATAM/macos-spice-client/releases)
(the fork has no published release yet — the first one is still pending), open it and drag
**MacOS Spice Client** to Applications.

The app is ad-hoc signed and not notarized by Apple. Each release lists the DMG's SHA-256
checksum (`.sha256` file) so you can verify the download.

The first time you open a downloaded copy, macOS blocks
it: verify the checksum, then open **System Settings › Privacy & Security** and click
**Open Anyway**. The Homebrew cask verifies the checksum but leaves Gatekeeper's quarantine
in place, so the same one-time approval applies.

### Build from source

Needs Xcode 26 or later (with the Metal Toolchain component).

```bash
git clone https://github.com/TUTARI-LATAM/macos-spice-client.git
cd macos-spice-client
xcodebuild -project SpiceClient.xcodeproj -scheme SpiceClient -configuration Release \
  -derivedDataPath build build
open "build/Build/Products/Release/MacOS Spice Client.app"
```

The protocol library builds and tests on its own: `cd Packages/SpiceKit && swift test`.

### Build a DMG

`scripts/make-dmg.sh` runs the package tests, builds a universal Release app, checks for Swift
warnings and code-signature problems, and writes a compressed DMG plus its SHA-256:

```bash
scripts/make-dmg.sh --version 0.7.0
# build/MacOS-Spice-Client-0.7.0.dmg (+ .sha256)
```

Use `--archs arm64` for a quicker local build, or `--app path/to/App.app` to package an app that
was already built. The full guide (release tags, stable builds, signing) is in
[docs/DMG.md](docs/DMG.md).

## Using it with Proxmox VE

1. Set the VM's **Display** to **SPICE** (Hardware › Display) if you want the full SPICE
   feature set (clipboard images, audio, USB, smartcard, folder sharing, multi-monitor).
   For a VNC-backed display (VirtIO-GPU/VirGL, standard VGA, Cirrus, VMware-compatible),
   use **Console → Open VNC Console** in the app's Virtual Machines window. See
   [docs/VNC.md](docs/VNC.md).
2. Click **Console › SPICE** in the Proxmox web interface and open the downloaded file —
   the ticket inside is valid for a few seconds and only once.

Recommended in the VM:
- **spice-vdagent** (Linux) or the **SPICE guest tools** (Windows) for the clipboard, file
  transfer, a seamless pointer and automatic resolution.
- **USB redirection**: add one *Spice Port* USB device per device you want to share
  (Hardware › Add › USB Device). A free port is also needed for a disc image or smartcard.
- **Sound**: add an audio device with the *SPICE* driver (Hardware › Add › Audio Device).
- **Hardware video decoding**: enable *Video Streaming* (Options › Spice Enhancements).

### Proxmox API access (optional)

For the Virtual Machines window, the Power menu and reconnecting with a fresh ticket, add
your server under **Settings › Proxmox** with an API token (Datacenter › Permissions ›
API Tokens). The token needs **VM.Audit**, **VM.PowerMgmt** and **VM.Console** — for
example the *PVEVMUser* role on `/vms`. If privilege separation is on, give the role to
the token itself, not only to its user.

When connecting from the VM list, the app also reads the VM configuration through the same
API token and shows dismissible warnings if the guest agent is disabled, the display is not
SPICE, or a configured disc image is a DMG or looks wrong for the guest OS. These warnings
never block the console; they only help spot a misconfigured VM. File-transfer destination
notes use the reported guest OS.

## Ravada

The Ravada portal UI is **hidden in this build** behind `AppFeatureFlags.ravadaUI` while the
integration is unfinished. The underlying implementation remains in the repository for later;
the visible app offers Proxmox, `.vv` files, Help and Settings only.

### Folder sharing (WebDAV)

Folder sharing exposes one Mac folder to the guest as a live WebDAV mount. It is **not** a
sync or mirror: changes are visible immediately while the session is connected, and the
folder permission is released when sharing stops or the session closes. App restart
requires choosing the folder again.

**One-button preparation:** in **Virtual Machines**, press the wrench button next to a VM.
The sheet shows the current display/QEMU-agent/folder-sharing state, the exact changes, and
then applies them and restarts the VM. A running VM is **shut down and started again** (not
just a guest reboot) so the new QEMU display/SPICE configuration is guaranteed to be active.
The preparation changes **only** display and folder sharing; the **QEMU guest agent is
optional** and is not modified. Clipboard and Send Files need `spice-vdagent`; folder
sharing needs `spice-webdavd`. The API token needs `VM.Audit`, `VM.Config.Options`,
`VM.Config.HWType` and `VM.PowerMgmt`; `VM.GuestAgent.Audit` is only for optional guest-OS
detection. A 403 is shown before anything is changed.

Manual Proxmox prerequisites if you prefer the web UI:

1. VM **Options → Spice Enhancements → Folder Sharing**. The equivalent command is
   `qm set <vmid> -spice_enhancements foldersharing=1` (admin permission required).
2. In the guest, install and start `spice-webdavd` (Linux package; on Windows, the
   WebClient/virtio-win support is not claimed by this client yet).
3. Connect with SPICE. In the VDI toolbar choose **Folder → Share Folder…**, pick a
   directory and optionally enable **Allow Guest to Write**.

**Guest commands** (the app detects the distribution through the QEMU guest agent and shows
a copyable list; if the agent is unavailable it shows generic alternatives):

Debian / Kali / Ubuntu:

```bash
sudo apt update
sudo apt install -y spice-webdavd
sudo systemctl enable --now spice-webdavd
```

RHEL / CentOS / Fedora / Rocky / Alma:

```bash
sudo dnf install -y spice-webdavd
sudo systemctl enable --now spice-webdavd
```

SUSE: `sudo zypper install -y spice-webdavd` · Arch: `sudo pacman -S --needed spice-webdavd`

Then mount `dav://localhost:9843` in the guest file manager (gvfs), or use davfs2:

```bash
sudo apt install davfs2
sudo mount -t davfs http://localhost:9843 /mnt/share
```

Windows Server: enable the WebClient service and map
`\\localhost@9843\DavWWWRoot`; this client does not implement WebDAV `LOCK`/`UNLOCK`,
so Windows write support is **not claimed** and read-only mounting is unverified.

If the QEMU guest agent is missing, the app cannot detect the distribution and shows the
generic commands. Installing `qemu-guest-agent` is optional; it is not needed for clipboard
(`spice-vdagent`), Send Files (`spice-vdagent`) or folder sharing (`spice-webdavd`).

Linux guest (gvfs): open `dav://localhost:9843` in the file manager, or mount with davfs2.
The guest sees a normal WebDAV folder; reads work in read-only mode. Writes are refused
until the write switch is enabled and confirmed. The switch allows the guest to overwrite
and delete files in the chosen folder, so use a dedicated folder when in doubt.

The VDI toolbar/Session menu shows the current state: *Folder sharing unavailable* (the
server did not offer the channel), *Waiting for spice-webdavd in the guest*, or *Shared:
<name>*. A waiting state is normal if the daemon starts after the console; it needs no
reconnect. If the daemon stops, the folder returns to waiting and the VDI session stays
connected. `LOCK`/`UNLOCK` are not implemented, so Windows guest write support is not
claimed; Linux gvfs/davfs2 and read-only mounts are the target.

The engine is bounded (8 guest connections, 64 KiB chunks, quotas and a free-space floor)
and serves only the selected folder. It is separate from **Send Files** (`FILE_XFER`),
which still has no guest destination path.

## Automatically opening browser downloads

Under **Settings › Downloads**, turn on **Open new .vv downloads automatically** and
choose your browser’s download folder. Existing files are ignored. New connection files
open after their contents stabilize and pass validation; browser temporary files are
ignored. Existing warnings for unencrypted connections still apply.

The helper runs while the app is running, including after all windows close. It stops
when you quit or turn it off. Folder access lasts for the current app session, so choose
the folder again after restarting. No login item or background service is installed.

## Documentation

- [Comparison with upstream SPICE and feature gaps](docs/COMPARACION-SPICE.md)
- [WebDAV folder sharing: usage and acceptance](docs/FOLDER_SHARING.md)
- [Proxmox display types, performance and Cmd+C/V](docs/DISPLAY-OPTIONS.md)
- [Native VNC console: architecture, auth caveats, limits and manual testing](docs/VNC.md)
- [WebDAV folder sharing design and security model](docs/review/05-webdav.md)
- [Proxmox VE integration notes](docs/PROXMOX.md)
- [Building and releasing DMGs](docs/DMG.md)
- [Multi-agent plan and protocol roadmap](docs/PLAN-EQUIPO.md)
- [Complete code review and improvement plan](docs/REVISION-COMPLETA.md)
- [Xcode build/test validation](docs/VALIDACION-XCODE.md)


## License

[MIT](LICENSE). SPICE protocol constants come from the BSD-licensed
[spice-protocol](https://gitlab.freedesktop.org/spice/spice-protocol) headers.

## Built-in Help and capability coverage

Choose **Help › MacOS Spice Client Help** (⌘?) or **Help** on Connections for the offline,
searchable guide. It covers Proxmox/.vv files, keyboard and windows, clipboard/file sending,
the native VNC console, folder sharing, audio/devices, disc images and troubleshooting.
Ravada help is hidden with the Ravada UI.
Help reuses the main window.

The client has substantial native SPICE coverage, but full protocol parity is not
claimed. See [the capability audit](docs/CLIENT_CAPABILITIES.md) for code evidence,
server/guest prerequisites, limitations and prioritized correctness/performance work.

The [development roadmap](docs/DEVELOPMENT_ROADMAP.md) orders the remaining work by
correctness, reusable foundations and measured benefit, with a completion gate per slice.
