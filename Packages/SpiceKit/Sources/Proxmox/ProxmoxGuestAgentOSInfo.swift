import Foundation

/// Guest OS families whose folder-sharing setup steps differ.
///
/// Derived from the QEMU guest agent's `guest-get-osinfo` when it answers, or only from
/// Proxmox's coarse `ostype` (`linux`/`windows`) when it does not. A distribution is never
/// guessed: unknown markers stay ``unknown`` and get generic guidance.
public enum ProxmoxGuestOSFamily: String, Sendable, Hashable, CaseIterable {
    /// Debian and its derivatives (Kali, Ubuntu, Mint, …): `apt`.
    case debian
    /// RHEL family (CentOS, Fedora, Rocky, Alma, Oracle, …): `dnf`.
    case rhel
    /// SUSE / openSUSE: `zypper`.
    case suse
    /// Arch Linux and derivatives: `pacman`.
    case arch
    /// Any Windows guest: the app has no supported write path (DAV class 1, no LOCK/UNLOCK).
    case windows
    /// Agent unavailable, or a distribution this app has no specific instructions for.
    case unknown

    public var displayName: String {
        switch self {
        case .debian: "Debian / Kali / Ubuntu"
        case .rhel: "RHEL / CentOS / Fedora / Rocky / Alma"
        case .suse: "SUSE / openSUSE"
        case .arch: "Arch Linux"
        case .windows: "Windows"
        case .unknown: "Unknown Linux or other"
        }
    }

    /// Classifies the guest agent's OS fields. Matching is token-based and conservative:
    /// only known distribution markers are recognised, so a miss falls back to ``unknown``
    /// instead of producing wrong package-manager commands.
    public static func classify(id: String?, name: String?, prettyName: String?) -> ProxmoxGuestOSFamily {
        let joined = [id, name, prettyName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
        guard !joined.isEmpty else { return .unknown }

        let tokens = Set(joined.split { !$0.isLetter && !$0.isNumber }.map(String.init))
        func hasAny(_ markers: Set<String>) -> Bool { !markers.isDisjoint(with: tokens) }

        if hasAny(["windows", "mswindows", "microsoft", "win32", "win64"]) { return .windows }
        if hasAny(["debian", "kali", "ubuntu", "linuxmint", "mint", "raspbian", "devuan",
                   "elementary", "zorin", "pop"]) {
            return .debian
        }
        if hasAny(["rhel", "centos", "fedora", "rocky", "alma", "almalinux", "oracle",
                   "amzn", "amazon", "scientific", "virtuozzo", "ol"])
            || joined.contains("red hat") {
            return .rhel
        }
        if hasAny(["suse", "sles", "opensuse", "leap", "tumbleweed", "sled"]) { return .suse }
        if hasAny(["arch", "archlinux", "manjaro", "endeavouros", "cachyos"]) { return .arch }
        return .unknown
    }
}

/// The guest OS as reported by `POST /nodes/{node}/qemu/{vmid}/agent/get-osinfo`
/// (QEMU `guest-get-osinfo`, available through Proxmox VE 7.2+).
public struct ProxmoxGuestAgentOSInfo: Sendable, Hashable {
    /// `os-release` `ID`, e.g. `ubuntu`, `rhel`, `opensuse-leap`, `mswindows`.
    public var id: String?
    /// `os-release` `NAME`.
    public var name: String?
    /// Proxmox/QEMU's `pretty-name`, e.g. "Ubuntu 24.04.1 LTS".
    public var prettyName: String?
    public var version: String?
    public var kernelRelease: String?
    public var machine: String?

    public init(id: String? = nil, name: String? = nil, prettyName: String? = nil,
                version: String? = nil, kernelRelease: String? = nil, machine: String? = nil) {
        self.id = id
        self.name = name
        self.prettyName = prettyName
        self.version = version
        self.kernelRelease = kernelRelease
        self.machine = machine
    }

    /// Decodes the `data` object of the API response. Proxmox wraps the agent result in a
    /// `result` object; a flat object is accepted too because older/newer builds differ.
    /// Returns `nil` when the payload contains none of the fields the agent documents.
    public init?(json: [String: Any]) {
        let fields: [String: Any]
        if let result = json["result"] as? [String: Any] {
            fields = result
        } else {
            fields = json
        }
        let id = Self.text(fields, "id")
        let name = Self.text(fields, "name")
        let prettyName = Self.text(fields, "pretty-name", "prettyName")
        let version = Self.text(fields, "version")
        let kernelRelease = Self.text(fields, "kernel-release", "kernelRelease")
        let machine = Self.text(fields, "machine")
        guard id != nil || name != nil || prettyName != nil || version != nil
            || kernelRelease != nil || machine != nil else {
            return nil
        }
        self.init(id: id, name: name, prettyName: prettyName, version: version,
                  kernelRelease: kernelRelease, machine: machine)
    }

    /// The classified family used to choose guest setup commands.
    public var family: ProxmoxGuestOSFamily {
        .classify(id: id, name: name, prettyName: prettyName)
    }

    /// Best human-readable name the agent reported.
    public var displayName: String {
        prettyName ?? name ?? id ?? "Unknown guest OS"
    }

    private static func text(_ fields: [String: Any], _ keys: String...) -> String? {
        for key in keys {
            if let value = fields[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}
