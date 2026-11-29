# C5 USB and ISO lifetime

USB redirection requires a server-provided slot. A disc image occupies one slot as a
read-only emulated CD/DVD drive; it does not modify the VM's configured disks.
Connection-file policy and guest filters still apply to emulated devices.

## Image selection and validation

- The picker offers only `.iso` and `.img`. A DMG is a UDIF macOS disk image, never a
  CD-ROM: it is refused with a clear message even if it reaches the mount entry point.
- Before a slot is reserved, `USBEmulation.DiscImageProbe` reads at most 64 KiB (16
  system-area sectors + 16 volume-descriptor sectors) and requires an ISO 9660 `CD001`
  descriptor (offset 32 769 for sector 16, boot records included) or a UDF volume
  recognition sequence (`BEA01` followed by `NSR02`/`NSR03`, which also matches
  ISO/UDF hybrid discs). Files without a disc signature are rejected instead of being
  attached; the image itself is never loaded into memory.

## Two simultaneous images

- Up to two `.iso`/`.img` images can be mounted at once, each on its own free usbredir
  slot. Host devices and the emulated smartcard reader share the same pool, so a VM with
  one slot still allows only one image. The Disc Image toolbar menu lists each mounted
  image with its own Eject action; "Mount ISO…" stays enabled only while fewer than two
  images are mounted and a slot is free.
- A reconnect restores all previously mounted images in insertion order, removing
  duplicates. App-restart persistence is deliberately not implemented: it would require
  storing and resolving security-scoped bookmarks on launch (no new entitlement is
  needed, but that work is out of scope for this change), so images are not remembered
  after quitting the app.

## Ownership

Each native attachment owns a UUID and a lease for its specific channel. Delayed
detach, guest-eject and shutdown work must release that attachment only, even if
the same slot or image URL is reused. The legacy slot-number API remains available
to SDK clients; the native app uses attachment leases.

Slot cleanup retains its reservation until device abort/close has completed.
Attach checks ownership after wire sends and fails if the channel closed or the
attachment ended meanwhile. A partially transmitted attachment closes that USB
channel rather than retrying an ambiguous handshake. Other SPICE channels remain
independent.

The native controller reserves pending capacity before opening a host device or
image, refuses duplicate operations, and prevents retired completions from
publishing into its UI. Normal feature cleanup does not cancel a task in the middle
of a socket write. A late successful attachment is released through its lease.
ISO file handles close explicitly, and successful security-scoped access remains
held until attachment cleanup completes.

## Acceptance

Automated lifecycle coverage passes for channel-close/attach overlap, cleanup
reservations and joining, stale attachment ownership, failed disconnects,
cancellation-aware transfer replies, reused packet IDs, explicit ISO closure, native pending-operation
shutdown and unavailable-device policy. Disc-image probing, two-image slot accounting,
third-image rejection and ordered/deduplicated reconnect restore now have automated
coverage (package `Disc image probe` suite and `USBControllerLifecycleTests`).
The Release build passes with Swift warnings treated as errors and its signature
verifies. Review has no outstanding findings. The user accepted ISO mount/read/
eject/remount and explicitly confirmed physical USB attach/release, including Mac
access after release, on the separate Release build with executable SHA-256
`a3da352e74fb100ca44396368883966fd4a6d9fe65d149a2f1513f207a5543fd`.
This accepts the slice on the tested deployment, not every device/guest combination.

The acceptance checklist is:

- With no USB slots, show an explanation and disable attachment actions.
- With a free slot, mount a disposable ISO, read a known file in the guest, then
  eject and mount it again. Confirm the VDI remains usable. With two free slots, mount
  two images, eject each one and confirm "Mount ISO…" tracks the two-image limit.
- Close a session while an attachment is pending; confirm no late device/UI state
  survives. Reconnect and verify both mounted images come back in their original order
  and that an ejected image does not reappear.
- If an eligible spare USB device is available, redirect and release it, checking
  that macOS regains access. Never use the only keyboard or mouse for this test.

Absent USB slots and pending-attach shutdown have automated coverage; separate live
acceptance of those branches was not established. Other absent USB hardware or
server configurations are recorded as unavailable coverage. Passing wire tests
does not imply hardware compatibility. Smartcard coverage is a separate slice;
isochronous transfers, bulk streams and buffered bulk receiving remain unsupported.
