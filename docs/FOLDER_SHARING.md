# Folder sharing (WebDAV) over SPICE

Status: implemented (M9). This document describes how to enable and validate it against
Proxmox VE and a Linux guest. It complements the design/security review in
[review/05-webdav.md](review/05-webdav.md).

## What it does

The app serves one selected Mac folder to the guest through the SPICE `webdav` port
channel. The guest runs `spice-webdavd`, which exposes the folder locally at
`http://localhost:9843`; the SPICE channel multiplexes the HTTP streams. The Mac side is
an in-process HTTP/1.1 + WebDAV class-1 server with **no listening TCP socket** and no new
entitlement. The only filesystem permission is the existing user-selected read-write access
for the chosen folder, held for the session only.

This is a live mount, not a sync or mirror:

- reads work in read-only mode;
- writes require the explicit **Allow Guest to Write** switch (per session);
- stopping sharing or ending the session releases the permission;
- app restart, reconnect or reopen requires choosing the folder again (no bookmarks).

## Proxmox prerequisites

On the Proxmox host (admin):

```bash
qm set <vmid> -spice_enhancements foldersharing=1
```

The VM must use SPICE display (`qxl`/`qxl2..4`). The equivalent UI option is
**VM → Options → Spice Enhancements → Folder Sharing**. Without it, the client's folder
menu shows *Folder sharing unavailable*; nothing else is affected.

## Guest prerequisites (Linux)

```bash
sudo apt install spice-webdavd        # Debian/Kali/Ubuntu
sudo systemctl enable --now spice-webdavd
```

Mount with gvfs (GNOME/Kali file manager):

```text
dav://localhost:9843
```

or with davfs2:

```bash
sudo apt install davfs2
sudo mount -t davfs http://localhost:9843 /mnt/share
```

If the daemon is installed after the console connected, it is enough to start it; the
client receives `PORT_EVENT OPENED` and becomes *ready* without reconnecting. If it stops,
the client returns to *waiting* and the VDI stays connected.

Windows: this client does not claim Windows write support yet. WebDAV `LOCK`/`UNLOCK` are
not implemented, so read-only mounting may work via the guest WebClient service but has
not been accepted here.

## macOS usage

1. Connect to the VM over SPICE.
2. In the VDI toolbar, open **Folder**.
   - **Share Folder…** / **Change Folder…** selects the directory.
   - The status line shows *Waiting for spice-webdavd in the guest* or *Shared: name*.
   - **Allow Guest to Write** asks for confirmation; after enabling, the guest can create,
     overwrite and delete files in that folder. Disable it to return to read-only.
   - **Stop Sharing** releases the security-scoped permission.
   - **Reveal in Finder** jumps to the selected folder.
3. The Session menu mirrors the same commands.

## Manual acceptance checklist

Run this against the tested Proxmox + Kali deployment:

- [ ] With `spice_enhancements foldersharing` **off**, the Folder menu says unavailable and
      the session is otherwise normal.
- [ ] With it on and `spice-webdavd` running, the menu says *Shared* and the guest can list
      the folder at `dav://localhost:9843`.
- [ ] Read-only mode: guest can open/download a file; a create/rename/delete attempt is
      refused (no change on the Mac).
- [ ] Enable write: guest can create a file, edit it, rename and delete it; changes appear
      immediately in Finder.
- [ ] Try `../` / symlink paths from the guest; they must not escape the selected folder.
- [ ] Stop sharing: guest mount fails or refreshes; the Mac folder is no longer served.
- [ ] Restart `spice-webdavd` while connected: client goes waiting -> ready; mount works
      again without reconnecting the VDI.
- [ ] Reconnect the VDI: the selected folder/security scope is handed to the new session;
      sharing works again without re-picking (unless the app was restarted).
- [ ] Quota/disk guard: a very large upload fails cleanly (HTTP 507/413) without freezing
      the VDI.
- [ ] No `com.apple.security.network.server` entitlement, no listener, no background access
      after stopping.

## Limits and known gaps

- 8 guest HTTP connections; 64 KiB output chunks; 384 KiB/client and 1 MiB/channel queued.
- HTTP: 8 KiB request line, 16 KiB head, 64 headers, 1 GiB absolute body cap; idle 120 s,
  head deadline 30 s.
- Filesystem: per-file 512 MiB, per-session 4 GiB, 2 000 entries, depth 32, path 1 024 B,
  free-space floor 256 MiB.
- WebDAV class 1 only: no `LOCK`/`UNLOCK`, no `PROPPATCH`; Windows write is unverified.
- PROPFIND `Depth: infinity` returns 403; clients must use Depth 0/1.
- DELETE removes pre-existing files when guest write is enabled (explicit consent). Atomic
  writes can leave a hidden `.name.spice-part-*` temp after a crash; it is not served as the
  target file.
- Not a sync/mirror; no app-restart persistence, no security-scoped bookmarks.
- Separate from `FILE_XFER` (Send Files), whose guest destination is still chosen by the
  guest agent.
