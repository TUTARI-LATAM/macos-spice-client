import Foundation

/// Guest-side setup steps for SPICE folder sharing, chosen from the detected operating system.
///
/// The app cannot install packages or run commands in the guest. These instructions are the
/// manual part of the flow: `spice-webdavd`, the QEMU guest agent (when it did not answer) and
/// the mount command for the shared folder. Windows is read-only guidance at best: the app
/// implements WebDAV class 1 and no `LOCK`/`UNLOCK`, so Windows write support is not claimed.
public struct GuestFolderSharingInstructions: Sendable, Hashable {
    /// One copyable guest command. `note` explains alternatives or caveats.
    public struct Command: Sendable, Hashable, Identifiable {
        public var text: String
        public var note: String?

        public var id: String { text }

        public init(text: String, note: String? = nil) {
            self.text = text
            self.note = note
        }
    }

    /// URL gvfs/davfs2 mounts on Linux. `spice-webdavd` listens on localhost inside the guest.
    public static let linuxMountURL = "dav://localhost:9843"
    /// Windows WebClient path for the same WebDAV endpoint.
    public static let windowsMountURL = #"\\localhost@9843\DavWWWRoot"#

    /// Classified family the commands belong to.
    public var family: ProxmoxGuestOSFamily
    /// Human-readable OS the app could identify, or an explicit "unknown/agent unavailable".
    public var detectedOSName: String
    /// `os-release` version reported by the agent, when available.
    public var osVersion: String?
    /// True when the family came from the QEMU guest agent; false for the coarse Proxmox
    /// `ostype` fallback or no detection at all.
    public var isDetectedByGuestAgent: Bool
    /// Mount URL/path to use in the guest.
    public var mountURL: String
    /// Commands in the order the guest should run them.
    public var commands: [Command]
    /// What the app cannot automate, including limitations that must not be hidden.
    public var manualOnlyNotes: [String]
    /// True when the guest agent did not answer, so detection and exact package guidance are
    /// missing and the manual notes include installing the agent.
    public var requiresGuestAgent: Bool
    /// Plain-text version of everything above for the sheet's Copy All button.
    public var copyText: String

    /// Builds instructions from the best available evidence. `osInfo` is authoritative;
    /// without it Proxmox's `ostype` can only distinguish Windows from "some Linux/other".
    public init(osInfo: ProxmoxGuestAgentOSInfo?, guestOS: ProxmoxGuestOS = .unknown) {
        let detectedByAgent = osInfo != nil
        let family: ProxmoxGuestOSFamily
        if let osInfo {
            family = osInfo.family
        } else if guestOS == .windows {
            // ostype is a VM declaration, not guest detection: use it only to avoid showing
            // Linux commands for a declared Windows VM, and say where the name came from.
            family = .windows
        } else {
            family = .unknown
        }
        let detectedOSName: String
        switch (osInfo, family) {
        case (let info?, _):
            detectedOSName = info.displayName
        case (nil, .windows):
            detectedOSName = "Windows (from Proxmox ostype; guest agent unavailable)"
        case (nil, _):
            detectedOSName = "Unknown (guest agent unavailable)"
        }

        let requiresGuestAgent = osInfo == nil
        let mountURL = family == .windows ? Self.windowsMountURL : Self.linuxMountURL
        let content = Self.content(for: family, requiresGuestAgent: requiresGuestAgent)

        self.family = family
        self.detectedOSName = detectedOSName
        self.osVersion = osInfo?.version
        self.isDetectedByGuestAgent = detectedByAgent
        self.mountURL = mountURL
        self.commands = content.commands
        self.manualOnlyNotes = content.manualOnlyNotes
        self.requiresGuestAgent = requiresGuestAgent
        self.copyText = Self.makeCopyText(detectedOSName: detectedOSName,
                                          osVersion: osInfo?.version, family: family,
                                          mountURL: mountURL, commands: content.commands,
                                          manualOnlyNotes: content.manualOnlyNotes)
    }

    // MARK: Content

    private struct Content {
        var commands: [Command]
        var manualOnlyNotes: [String]
    }

    private static func content(for family: ProxmoxGuestOSFamily,
                                requiresGuestAgent: Bool) -> Content {
        let commonMountNotes = [
            "Run these steps inside the guest (its console, SSH or terminal): this app cannot install packages or run commands in the guest.",
            "Choose either the gvfs mount (gio or the Files app) or davfs2, not both.",
            "The SPICE session must be connected: folder sharing exists only while the session is open.",
            "Reboot the guest if a newly installed agent or spice-webdavd is not picked up.",
        ]
        switch family {
        case .debian:
            return Content(commands: [
                Command(text: "sudo apt update"),
                Command(text: "sudo apt install -y spice-webdavd"),
                Command(text: "sudo systemctl enable --now spice-webdavd"),
                Command(text: "gio mount dav://localhost:9843",
                        note: "Or in the Files app: Other Locations → Connect to Server → dav://localhost:9843"),
                Command(text: "sudo apt install -y davfs2", note: "Alternative to gvfs."),
                Command(text: "sudo mkdir -p /mnt/spice-share"),
                Command(text: "sudo mount -t davfs http://localhost:9843 /mnt/spice-share",
                        note: "davfs2 may ask for a user name and password; WebDAV credentials are ignored."),
            ], manualOnlyNotes: commonMountNotes + [
                "The Debian/Kali/Ubuntu commands above install spice-webdavd and the mount tools themselves; a reboot is normally not needed on these distributions.",
            ])

        case .rhel:
            return Content(commands: [
                Command(text: "sudo dnf install -y spice-webdavd",
                        note: "Package availability varies by RHEL version and enabled repositories."),
                Command(text: "sudo systemctl enable --now spice-webdavd"),
                Command(text: "gio mount dav://localhost:9843",
                        note: "Or in the Files app: Other Locations → Connect to Server → dav://localhost:9843"),
                Command(text: "sudo dnf install -y davfs2", note: "Alternative to gvfs."),
                Command(text: "sudo mkdir -p /mnt/spice-share"),
                Command(text: "sudo mount -t davfs http://localhost:9843 /mnt/spice-share",
                        note: "davfs2 may ask for a user name and password; WebDAV credentials are ignored."),
            ], manualOnlyNotes: commonMountNotes + [
                "Spice package availability varies by RHEL version and repository (for example EPEL or a vendor repository). If dnf cannot find spice-webdavd or davfs2, enable the repository that provides them or install the package manually.",
            ])

        case .suse:
            return Content(commands: [
                Command(text: "sudo zypper install -y spice-webdavd"),
                Command(text: "sudo systemctl enable --now spice-webdavd"),
                Command(text: "gio mount dav://localhost:9843",
                        note: "Or in the Files app: Other Locations → Connect to Server → dav://localhost:9843"),
                Command(text: "sudo zypper install -y davfs2", note: "Alternative to gvfs."),
                Command(text: "sudo mkdir -p /mnt/spice-share"),
                Command(text: "sudo mount -t davfs http://localhost:9843 /mnt/spice-share",
                        note: "davfs2 may ask for a user name and password; WebDAV credentials are ignored."),
            ], manualOnlyNotes: commonMountNotes + [
                "If zypper cannot find spice-webdavd, enable the repository that provides it for your SUSE release and install it again.",
            ])

        case .arch:
            return Content(commands: [
                Command(text: "sudo pacman -S --needed spice-webdavd"),
                Command(text: "sudo systemctl enable --now spice-webdavd"),
                Command(text: "gio mount dav://localhost:9843",
                        note: "Or in the Files app: Other Locations → Connect to Server → dav://localhost:9843"),
                Command(text: "sudo pacman -S --needed davfs2", note: "Alternative to gvfs."),
                Command(text: "sudo mkdir -p /mnt/spice-share"),
                Command(text: "sudo mount -t davfs http://localhost:9843 /mnt/spice-share",
                        note: "davfs2 may ask for a user name and password; WebDAV credentials are ignored."),
            ], manualOnlyNotes: commonMountNotes + [
                "spice-webdavd must be available in the configured Arch repositories; if it is not, install the package that provides it before starting the service.",
            ])

        case .windows:
            var commands: [Command] = [
                Command(text: "Get-Service WebClient"),
                Command(text: "Set-Service -Name WebClient -StartupType Manual",
                        note: "Run PowerShell as administrator."),
                Command(text: "Start-Service WebClient"),
                Command(text: #"net use Z: \\localhost@9843\DavWWWRoot"#,
                        note: "May be read-only or fail to open."),
            ]
            var notes = [
                "Windows write support is not claimed: this app implements WebDAV class 1 and does not implement LOCK/UNLOCK, which the Windows WebClient needs for writing. Treat a mapped drive as read-only.",
                "spice-webdavd for Windows is installed by the spice-guest-tools installer; it cannot be installed from this app.",
                "The WebClient service is often disabled by default on Windows Server; enabling it needs administrator rights.",
                "Reboot Windows after installing guest tools or upgrading the agent.",
            ]
            if requiresGuestAgent {
                commands.insert(Command(text: "Get-Service QEMU-GA", note: "The guest agent service is usually named QEMU-GA on Windows."), at: 0)
                notes.append("The QEMU guest agent did not answer, so Windows was identified only from the VM's Proxmox ostype. Install the virtio-win guest tools manually: run virtio-win-guest-tools.exe from the virtio-win ISO, or qemu-ga-x86_64.msi on a 64-bit guest, then reboot. The QEMU agent is only used for OS detection and Proxmox guest operations; clipboard and file sending use spice-vdagent, not the QEMU agent.")
            }
            return Content(commands: commands, manualOnlyNotes: notes)

        case .unknown:
            var commands: [Command] = []
            var notes = [
                "The guest OS could not be detected, so these commands are generic. Use the package manager and package names that match the guest distribution; availability varies.",
                "The app cannot install packages or run commands in the guest.",
                "Choose either the gvfs mount (gio or the Files app) or davfs2, not both.",
                "The SPICE session must be connected: folder sharing exists only while the session is open.",
            ]
            if requiresGuestAgent {
                commands.append(Command(text: "# Install the QEMU guest agent with the line for your distribution, then start it:",
                                        note: "Installing the agent lets the app detect the exact distribution next time."))
                commands.append(Command(text: "sudo apt install -y qemu-guest-agent        # Debian / Ubuntu / Kali"))
                commands.append(Command(text: "sudo dnf install -y qemu-guest-agent        # Fedora / RHEL / Rocky / Alma"))
                commands.append(Command(text: "sudo zypper install -y qemu-guest-agent     # SUSE"))
                commands.append(Command(text: "sudo pacman -S --needed qemu-guest-agent    # Arch"))
                commands.append(Command(text: "sudo systemctl enable --now qemu-guest-agent"))
                notes.append("The QEMU guest agent did not answer. Install and start it first (commands above), then reopen this preparation step so the app can detect the distribution and show exact commands.")
            }
            commands.append(Command(text: "# Install spice-webdavd with the line for your distribution, then start it:"))
            commands.append(Command(text: "sudo apt install -y spice-webdavd           # Debian / Ubuntu / Kali"))
            commands.append(Command(text: "sudo dnf install -y spice-webdavd           # Fedora / RHEL / Rocky / Alma"))
            commands.append(Command(text: "sudo zypper install -y spice-webdavd        # SUSE"))
            commands.append(Command(text: "sudo pacman -S --needed spice-webdavd       # Arch"))
            commands.append(Command(text: "sudo systemctl enable --now spice-webdavd"))
            commands.append(Command(text: "gio mount dav://localhost:9843",
                                    note: "Or in the Files app: Other Locations → Connect to Server → dav://localhost:9843"))
            commands.append(Command(text: "# Or mount with davfs2 (install davfs2 with your package manager first):"))
            commands.append(Command(text: "sudo mkdir -p /mnt/spice-share"))
            commands.append(Command(text: "sudo mount -t davfs http://localhost:9843 /mnt/spice-share",
                                    note: "davfs2 may ask for a user name and password; WebDAV credentials are ignored."))
            notes.append("If spice-webdavd is not in the distribution's repositories, install it from the distribution's spice packages or source before starting the service.")
            return Content(commands: commands, manualOnlyNotes: notes)
        }
    }

    private static func makeCopyText(detectedOSName: String, osVersion: String?,
                                     family: ProxmoxGuestOSFamily, mountURL: String,
                                     commands: [Command], manualOnlyNotes: [String]) -> String {
        var lines: [String] = []
        lines.append("SPICE folder sharing — guest setup")
        lines.append("Detected OS: \(detectedOSName) (\(family.displayName))")
        if let osVersion, !osVersion.isEmpty {
            lines.append("Version: \(osVersion)")
        }
        lines.append("Mount URL: \(mountURL)")
        lines.append("")
        lines.append("Commands:")
        for command in commands {
            lines.append(command.text)
            if let note = command.note {
                lines.append("  # \(note)")
            }
        }
        if !manualOnlyNotes.isEmpty {
            lines.append("")
            lines.append("What still needs manual action:")
            for note in manualOnlyNotes {
                lines.append("- \(note)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
