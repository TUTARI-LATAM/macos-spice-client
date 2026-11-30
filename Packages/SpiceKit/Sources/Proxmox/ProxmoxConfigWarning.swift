import Foundation

/// A non-fatal issue found in a Proxmox VM's configuration before/after opening its SPICE
/// console. Warnings never block a connection: the app shows them and lets the user decide
/// (AGENTS.md §7d). They are derived only from the VM's own config; no attempt is made to
/// weaken any connection or transport check.
public enum ProxmoxConfigWarning: Sendable, Hashable, Identifiable {
    /// `agent` is missing or not `1`.
    case guestAgentDisabled
    /// `spice_enhancements` is configured but does not enable folder sharing.
    case folderSharingDisabled
    /// `vga` is not Proxmox's SPICE display option (QXL).
    case displayIsNotSPICE(ProxmoxDisplay)
    /// A CD/DVD volume is a DMG, which is never a valid ISO/UDF CD-ROM image.
    case discImageIsDMG(fileName: String)
    /// A CD/DVD volume is neither `.iso` nor `.img`.
    case discImageFormatUnsupported(fileName: String)
    /// The disc image name suggests a different OS family than the VM's `ostype`.
    case discImageMayNotMatchGuestOS(guestOS: ProxmoxGuestOS, fileName: String)

    public var id: String {
        switch self {
        case .guestAgentDisabled: "agent"
        case .folderSharingDisabled: "foldersharing"
        case .displayIsNotSPICE(let display): "display:\(display.displayName)"
        case .discImageIsDMG(let fileName): "dmg:\(fileName)"
        case .discImageFormatUnsupported(let fileName): "format:\(fileName)"
        case .discImageMayNotMatchGuestOS(let guestOS, let fileName): "os:\(guestOS.rawValue):\(fileName)"
        }
    }

    public var title: String {
        switch self {
        case .guestAgentDisabled: "Guest agent is disabled"
        case .folderSharingDisabled: "Folder sharing is off"
        case .displayIsNotSPICE: "Display isn't set to SPICE"
        case .discImageIsDMG: "DMG can't be used as a CD-ROM"
        case .discImageFormatUnsupported: "Disc image format may not work"
        case .discImageMayNotMatchGuestOS: "Disc image may not match the guest OS"
        }
    }

    public var message: String {
        switch self {
        case .guestAgentDisabled:
            "The VM's QEMU guest agent is disabled (agent: 0). This is optional and separate from "
                + "SPICE clipboard/file sharing, which need spice-vdagent, and folder sharing, which "
                + "needs spice-webdavd. Enable the QEMU Guest Agent only if you want the app to detect "
                + "the guest OS or coordinate guest operations; it is not required for clipboard, "
                + "file transfer, resize or folder sharing."
        case .folderSharingDisabled:
            "The VM's Spice Enhancements are configured but folder sharing is off, so the guest "
                + "cannot mount a shared Mac folder. Enable Spice Enhancements → Folder Sharing "
                + "(qm set <vmid> -spice_enhancements foldersharing=1) and run spice-webdavd in "
                + "the guest if you want to use folder sharing. Nothing else is affected."
        case .displayIsNotSPICE(let display):
            "The VM's display is set to \(display.displayName). Proxmox's SPICE display option uses "
                + "QXL (vga: qxl); choose Display → SPICE in the VM hardware if the console or guest "
                + "resizing misbehaves. The connection is still attempted."
        case .discImageIsDMG(let fileName):
            "“\(fileName)” is a DMG disk image. A DMG is not an ISO/UDF image and can never be used "
                + "as a CD-ROM here or in Proxmox. Replace it with an .iso or .img file."
        case .discImageFormatUnsupported(let fileName):
            "“\(fileName)” isn't an .iso or .img file. Proxmox can only attach ISO/UDF disc images "
                + "as a CD-ROM; the guest may not see this drive."
        case .discImageMayNotMatchGuestOS(let guestOS, let fileName):
            "“\(fileName)” looks like a different operating system's installer, but the VM is "
                + "configured as \(guestOS.displayName). Check the VM's CD/DVD drive before "
                + "installing."
        }
    }

    /// Pure evaluation of the VM configuration. Agent and display checks always apply; disc
    /// checks use the guest OS and the CD/DVD volumes.
    public static func warnings(for config: ProxmoxVMConfig) -> [ProxmoxConfigWarning] {
        var warnings: [ProxmoxConfigWarning] = []
        if !config.agentEnabled { warnings.append(.guestAgentDisabled) }
        // Only an explicit `spice_enhancements` without folder sharing is a misconfiguration:
        // warning when the key is absent would flag nearly every VM on every connection.
        if config.folderSharingEnabled == false { warnings.append(.folderSharingDisabled) }
        if !config.display.isSPICE { warnings.append(.displayIsNotSPICE(config.display)) }
        for image in config.discImages {
            switch image.format {
            case .dmg:
                warnings.append(.discImageIsDMG(fileName: image.fileName))
            case .other:
                warnings.append(.discImageFormatUnsupported(fileName: image.fileName))
            case .iso, .img:
                if let mismatch = guestOSMismatch(guestOS: config.guestOS, fileName: image.fileName) {
                    warnings.append(mismatch)
                }
            }
        }
        return warnings
    }

    // MARK: Heuristics

    static let linuxInstallerMarkers = [
        "linux", "ubuntu", "debian", "fedora", "centos", "rhel", "rocky", "alma", "suse",
        "opensuse", "archlinux", "manjaro", "mint", "kali", "alpine", "oraclelinux", "el8", "el9",
    ]
    static let windowsInstallerMarkers = [
        "windows", "win10", "win11", "win7", "win8", "win2k", "winsrv", "server20",
        "en-us", "en_windows",
    ]

    /// Only warns when the name is unambiguous. Disc names are free text, so a miss is safer
    /// than a false warning.
    static func guestOSMismatch(guestOS: ProxmoxGuestOS, fileName: String) -> ProxmoxConfigWarning? {
        let name = fileName.lowercased()
        if guestOS == .windows, linuxInstallerMarkers.contains(where: { name.contains($0) }) {
            return .discImageMayNotMatchGuestOS(guestOS: guestOS, fileName: fileName)
        }
        if guestOS == .linux, windowsInstallerMarkers.contains(where: { name.contains($0) }) {
            return .discImageMayNotMatchGuestOS(guestOS: guestOS, fileName: fileName)
        }
        return nil
    }
}
