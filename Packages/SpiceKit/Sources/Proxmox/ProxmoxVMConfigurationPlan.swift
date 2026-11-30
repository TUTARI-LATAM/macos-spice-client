import Foundation

/// One option the preparation flow would change, with the values shown in the confirmation
/// sheet. Nothing outside the plan's ``ProxmoxVMConfigurationPlan/values`` is ever written.
public struct ProxmoxVMConfigChange: Sendable, Hashable, Identifiable {
    public enum Setting: String, Sendable, Hashable, CaseIterable {
        case folderSharing
        case display
        case guestAgent

        public var displayName: String {
            switch self {
            case .folderSharing: "Folder sharing"
            case .display: "Display"
            case .guestAgent: "Guest agent"
            }
        }
    }

    /// Which user-visible setting this change belongs to.
    public var setting: Setting
    /// Proxmox configuration key (`spice_enhancements`, `vga`, `agent`).
    public var key: String
    /// Current raw value, or `nil` when the key is absent (Proxmox default applies).
    public var currentValue: String?
    /// Value the plan writes.
    public var proposedValue: String

    public var id: String { "\(setting.rawValue):\(key)" }

    public var title: String {
        switch setting {
        case .folderSharing: "Enable Spice Enhancements folder sharing"
        case .display: "Switch the display to SPICE (QXL)"
        case .guestAgent: "Enable the QEMU guest agent"
        }
    }

    public var detail: String {
        switch setting {
        case .folderSharing:
            "Without foldersharing=1 Proxmox never offers the SPICE webdav channel, so no folder can be shared."
        case .display:
            "Sets vga to qxl, which is Proxmox's SPICE display option. Without it the session has no SPICE display."
        case .guestAgent:
            "Sets agent to 1 so clipboard, file sending and guest OS detection can work. The guest also needs the agent installed and running."
        }
    }

    public init(setting: Setting, key: String, currentValue: String?, proposedValue: String) {
        self.setting = setting
        self.key = key
        self.currentValue = currentValue
        self.proposedValue = proposedValue
    }
}

/// Pure, deterministic plan for preparing a Proxmox VM for SPICE folder sharing.
///
/// It only ever proposes three options — `spice_enhancements` (folder sharing), `vga` (SPICE
/// display) and `agent` — and preserves every comma-separated sub-option already present.
/// `ostype`, disks, network, cloud-init, TLS and all other configuration are deliberately
/// untouched. An empty plan means the VM is already configured; the caller can then skip the
/// write and the reboot entirely.
public struct ProxmoxVMConfigurationPlan: Sendable, Hashable {
    /// The configuration the plan was built from.
    public var config: ProxmoxVMConfig
    /// Form values to `PUT …/config`; only keys that are actually changing.
    public var values: [String: String]
    /// Exact, user-presentable changes, in a stable order.
    public var changes: [ProxmoxVMConfigChange]

    public init(config: ProxmoxVMConfig) {
        self.config = config
        var values: [String: String] = [:]
        var changes: [ProxmoxVMConfigChange] = []

        // Folder sharing: `nil` (key absent) or an explicit off value both need foldersharing=1.
        if config.folderSharingEnabled != true {
            let proposed = Self.enablingFolderSharing(in: config.spiceEnhancements)
            values["spice_enhancements"] = proposed
            changes.append(ProxmoxVMConfigChange(
                setting: .folderSharing, key: "spice_enhancements",
                currentValue: config.spiceEnhancements, proposedValue: proposed))
        }

        // Display: Proxmox stores the SPICE option as `vga: qxl` (qxl2…qxl4 are also SPICE and
        // are preserved). Any other display gets a plain qxl; existing vga options are dropped
        // because `qxl` is what the SPICE session needs.
        if !config.display.isSPICE {
            values["vga"] = "qxl"
            changes.append(ProxmoxVMConfigChange(
                setting: .display, key: "vga",
                currentValue: config.vga, proposedValue: "qxl"))
        }

        // Guest agent: a valid enabled value is never rewritten; disabled values keep their
        // other sub-options (fstrim_cloned_disks, freeze-fs, …) where present.
        if !config.agentEnabled {
            let proposed = Self.enablingGuestAgent(in: config.agentConfig)
            values["agent"] = proposed
            changes.append(ProxmoxVMConfigChange(
                setting: .guestAgent, key: "agent",
                currentValue: config.agentConfig, proposedValue: proposed))
        }

        self.values = values
        self.changes = changes
    }

    /// True when there is nothing to write: the VM is already configured for folder sharing.
    public var isAlreadyConfigured: Bool { changes.isEmpty }

    /// The QEMU options in this plan are not hot-pluggable, so a running VM must restart
    /// before they take effect. An empty plan never asks for a reboot.
    public var requiresReboot: Bool { !changes.isEmpty }

    /// Merges `foldersharing=1` into an existing `spice_enhancements` value, preserving the
    /// other keys and their order (`videostreaming=all` stays). An absent value becomes just
    /// `foldersharing=1`; an explicit off value is replaced in place.
    static func enablingFolderSharing(in value: String?) -> String {
        var output: [String] = []
        var replaced = false
        for token in commaTokens(value) {
            let name = token.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
            if name == "foldersharing" {
                // Keep the first foldersharing token's position; drop duplicates.
                if !replaced {
                    output.append("foldersharing=1")
                    replaced = true
                }
            } else {
                output.append(token)
            }
        }
        if !replaced { output.append("foldersharing=1") }
        return output.joined(separator: ",")
    }

    /// Enables the guest agent while keeping its other sub-options. `agent=0` becomes `1`,
    /// `agent=enabled=0,freeze-fs=1` becomes `enabled=1,freeze-fs=1`, and
    /// `agent=0,fstrim_cloned_disks=1` becomes `1,fstrim_cloned_disks=1`.
    static func enablingGuestAgent(in value: String?) -> String {
        var output = commaTokens(value)
        guard !output.isEmpty else { return "1" }
        let first = output[0]
        let parts = first.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        let name = parts.first.map { String($0).trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        if parts.count == 2 && name == "enabled" {
            output[0] = "enabled=1"
        } else {
            output[0] = "1"
        }
        return output.joined(separator: ",")
    }

    private static func commaTokens(_ value: String?) -> [String] {
        guard let value else { return [] }
        return value.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
