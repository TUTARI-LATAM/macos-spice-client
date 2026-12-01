import Foundation

/// Guest OS family derived from Proxmox's `ostype` (`qm.conf(5)`).
public enum ProxmoxGuestOS: String, Sendable, Hashable, CaseIterable {
    case linux
    case windows
    case other
    case unknown

    /// `l24`/`l26` are Linux; `win*`, `w2k*`, `wvista` and `wxp` are Windows.
    public init(ostype: String?) {
        guard let raw = ostype?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            self = .unknown
            return
        }
        if raw.hasPrefix("win") || raw.hasPrefix("w2k") || raw.hasPrefix("wvista") || raw.hasPrefix("wxp") {
            self = .windows
        } else if raw.hasPrefix("l"), raw.dropFirst().allSatisfy(\.isNumber) {
            self = .linux
        } else if raw == "solaris" || raw == "other" {
            self = .other
        } else {
            self = .unknown
        }
    }

    public var displayName: String {
        switch self {
        case .linux: "Linux"
        case .windows: "Windows"
        case .other: "a non-Windows guest"
        case .unknown: "an unknown guest"
        }
    }
}

/// Display hardware reported by Proxmox's `vga` key. Proxmox's "Display → SPICE" option is
/// stored as `vga: qxl` (with `qxl2`…`qxl4` for multiple monitors), so the SPICE check is a
/// check of this value.
public enum ProxmoxDisplay: Sendable, Hashable {
    case spice
    case virtioGPU
    case standard
    case cirrus
    case vmware
    case none
    case other(String)

    public init(vga: String?) {
        guard let raw = vga?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            self = .standard
            return
        }
        let type = String(raw.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
        switch type {
        case "std", "": self = .standard
        case "cirrus": self = .cirrus
        case "vmware": self = .vmware
        case "qxl", "qxl2", "qxl3", "qxl4": self = .spice
        case "virtio", "virtio-gpu", "virtio-gl", "virtiogpu": self = .virtioGPU
        case "none": self = .none
        default: self = .other(type)
        }
    }

    /// True only for Proxmox's SPICE display option (QXL).
    public var isSPICE: Bool { self == .spice }

    public var displayName: String {
        switch self {
        case .spice: "SPICE (QXL)"
        case .virtioGPU: "VirtIO-GPU"
        case .standard: "Standard VGA"
        case .cirrus: "Cirrus"
        case .vmware: "VMware compatible"
        case .none: "none"
        case .other(let type): type
        }
    }
}

/// A CD/DVD volume attached to a Proxmox VM.
public struct ProxmoxConfigDiscImage: Sendable, Hashable {
    /// Config key, e.g. `ide2`.
    public var key: String
    /// Volume ID, e.g. `local:iso/debian-12.5.0-amd64-netinst.iso`.
    public var volume: String
    /// Last path component, for warnings and display.
    public var fileName: String
    public var format: ProxmoxDiscImageFormat
}

/// File extension of a Proxmox CD/DVD volume. Only `.iso`/`.img` are disc images the client
/// can emulate; a DMG is never valid as a CD-ROM.
public enum ProxmoxDiscImageFormat: String, Sendable, Hashable {
    case iso
    case img
    case dmg
    case other
}

/// A typed subset of `GET /nodes/{node}/qemu/{vmid}/config` (PVE `qm.conf` keys).
///
/// Proxmox has no `display` key: the display type is the `vga` property, whose `qxl` value is
/// the web UI's "SPICE" option. The typed ``display`` property hides that mapping.
public struct ProxmoxVMConfig: Sendable, Hashable {
    /// Raw `ostype` (`l26`, `win11`, …), when present.
    public var ostype: String?
    public var guestOS: ProxmoxGuestOS
    /// Raw `agent` value, e.g. `1` or `1,fstrim_cloned_disks=1`.
    public var agentConfig: String?
    /// `agent` starts with `1`: the guest agent is enabled for the VM.
    public var agentEnabled: Bool
    /// Raw `vga` value, when present (defaults to `std`).
    public var vga: String?
    public var display: ProxmoxDisplay
    /// Raw `spice_enhancements` value, e.g. `foldersharing=1`.
    public var spiceEnhancements: String?
    /// Proxmox's Spice Enhancements → Folder Sharing (`spice_enhancements: foldersharing=1`).
    /// `nil` when the key is absent, so callers can distinguish "not configured" from an
    /// explicit off value.
    public var folderSharingEnabled: Bool?
    /// CD/DVD volumes that Proxmox would present to the guest.
    public var discImages: [ProxmoxConfigDiscImage]
    /// Raw values of the VM's drive keys (`ide*`, `sata*`, `scsi*`, `virtio*`, `cdrom`).
    public var driveKeys: [String: String]
    /// SHA-1 digest of the VM's configuration file, as returned by `GET …/config`.
    /// ``ProxmoxClient/updateVMConfig(node:vmid:values:digest:)`` sends it so Proxmox can
    /// reject the write if another user changed the config in the meantime.
    public var digest: String?

    public init(ostype: String? = nil, agentConfig: String? = nil, vga: String? = nil,
                spiceEnhancements: String? = nil,
                discImages: [ProxmoxConfigDiscImage] = [], driveKeys: [String: String] = [:],
                digest: String? = nil) {
        self.ostype = ostype
        self.guestOS = ProxmoxGuestOS(ostype: ostype)
        self.agentConfig = agentConfig
        self.agentEnabled = Self.isAgentEnabled(agentConfig)
        self.vga = vga
        self.display = ProxmoxDisplay(vga: vga)
        self.driveKeys = driveKeys
        self.spiceEnhancements = spiceEnhancements
        self.folderSharingEnabled = Self.folderSharingEnabled(in: spiceEnhancements)
        self.discImages = discImages
        self.digest = digest
    }

    /// Decodes the `data` object returned by `GET /nodes/{node}/qemu/{vmid}/config`.
    public init(json: [String: Any]) {
        var drives: [String: String] = [:]
        var images: [ProxmoxConfigDiscImage] = []
        for (key, value) in json where Self.isDriveKey(key) {
            guard let text = Self.text(value) else { continue }
            drives[key] = text
            if let image = Self.discImage(key: key, value: text) { images.append(image) }
        }
        // `cdrom` is an alias for `ide2`; keep one entry per volume so warnings aren't repeated.
        var seenVolumes = Set<String>()
        let uniqueImages = images.filter { seenVolumes.insert($0.volume).inserted }
        self.init(ostype: Self.text(json["ostype"]), agentConfig: Self.text(json["agent"]),
                  vga: Self.text(json["vga"]),
                  spiceEnhancements: Self.text(json["spice_enhancements"]),
                  discImages: uniqueImages.sorted { $0.key.localizedStandardCompare($1.key) == .orderedAscending },
                  driveKeys: drives,
                  digest: Self.text(json["digest"]))
    }

    // MARK: Parsing helpers

    /// Parses `spice_enhancements` (`foldersharing=1`, possibly with other settings).
    /// Absent key → `nil`; present but without `foldersharing` → `false` (Proxmox defaults it
    /// off); explicit value → its boolean interpretation.
    static func folderSharingEnabled(in config: String?) -> Bool? {
        guard let config else { return nil }
        for token in config.split(separator: ",") {
            let parts = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2,
                  parts[0].trimmingCharacters(in: .whitespaces).lowercased() == "foldersharing" else {
                continue
            }
            return ["1", "on", "true", "yes"].contains(
                parts[1].trimmingCharacters(in: .whitespaces).lowercased())
        }
        return false
    }

    static func isAgentEnabled(_ config: String?) -> Bool {
        guard let config else { return false }
        let first = config.split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let withoutKey = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).last ?? ""
        return withoutKey.trimmingCharacters(in: .whitespaces) == "1"
    }

    static func isDriveKey(_ key: String) -> Bool {
        if key == "cdrom" { return true }
        for prefix in ["ide", "sata", "scsi", "virtio"] where key.hasPrefix(prefix) {
            let suffix = key.dropFirst(prefix.count)
            if !suffix.isEmpty, suffix.allSatisfy(\.isNumber) { return true }
        }
        return false
    }

    /// Parses `local:iso/image.iso,media=cdrom,…`. Cloud-init drives and ordinary disks also
    /// use `media=cdrom` in some configurations, so only ISO storage volumes with a disc-image
    /// extension are returned.
    static func discImage(key: String, value: String) -> ProxmoxConfigDiscImage? {
        let options = value.split(separator: ",", omittingEmptySubsequences: false)
        // `cdrom` is an alias for `ide2` and has no `media=` option of its own.
        guard key == "cdrom" || options.count >= 2 else { return nil }
        let hasCDROMMedia = key == "cdrom"
            || options.dropFirst().contains { $0.lowercased().hasPrefix("media=cdrom") }
        guard hasCDROMMedia else { return nil }
        var volume = String(options[0]).trimmingCharacters(in: .whitespaces)
        if volume.lowercased().hasPrefix("file=") { volume = String(volume.dropFirst(5)) }
        guard !volume.isEmpty, volume.lowercased() != "none" else { return nil }
        let fileName = volume.split(separator: "/").last.map(String.init) ?? volume
        let fileExtension = (fileName as NSString).pathExtension.lowercased()
        let format: ProxmoxDiscImageFormat = switch fileExtension {
        case "iso": .iso
        case "img": .img
        case "dmg": .dmg
        default: .other
        }
        // `local-lvm:vm-100-cloudinit` is a cloud-init drive, not a user disc.
        guard format != .other || volume.lowercased().contains(":iso/") else { return nil }
        return ProxmoxConfigDiscImage(key: key, volume: volume, fileName: fileName, format: format)
    }

    static func text(_ value: Any?) -> String? {
        switch value {
        case let string as String: string
        case let number as NSNumber: number.stringValue
        default: nil
        }
    }
}

extension ProxmoxDisplay {
    /// Whether the native VNC console is the recommended backend for this display type.
    ///
    /// Proxmox serves the QXL/SPICE display over SPICE; VirtIO-GPU/VirGL, standard VGA,
    /// Cirrus and VMware-compatible displays are offered to `noVNC` as VNC consoles, and
    /// `vncproxy` normally works for them. This is guidance for the VM list, not a
    /// capability guarantee: the VNC action stays available for every display.
    public var prefersVNCConsole: Bool {
        switch self {
        case .spice, .none: false
        case .virtioGPU, .standard, .cirrus, .vmware, .other: true
        }
    }
}
