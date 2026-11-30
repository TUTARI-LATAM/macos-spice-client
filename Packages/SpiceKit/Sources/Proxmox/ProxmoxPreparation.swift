import Foundation

/// Errors specific to the one-button preparation flow. The configuration and power errors
/// themselves stay ``ProxmoxError`` values so existing callers keep their handling.
public enum ProxmoxPreparationError: Error, Equatable, Sendable, LocalizedError {
    /// The VM configuration could not be read, so the app cannot tell what to change. This is
    /// deliberately distinct from "already configured": claiming a VM is prepared without
    /// being able to verify it would hide a permission problem.
    case cannotVerifyConfiguration(reason: String)
    /// The VM did not reach the expected power state after the preparation actions.
    case didNotReachRunningState(reason: String)

    public var errorDescription: String? {
        switch self {
        case .cannotVerifyConfiguration(let reason):
            "The app couldn’t read the VM’s configuration, so it can’t verify what needs changing. "
                + "The API token needs VM.Audit on the VM (and VM.Config.Options, VM.Config.HWType, "
                + "VM.PowerMgmt and VM.GuestAgent.Audit to prepare it). (\(reason))"
        case .didNotReachRunningState(let reason):
            "The VM didn’t come back to a running state. \(reason)"
        }
    }
}

/// One row of the "current setup" grid shown before applying changes.
public struct ProxmoxPreparationStatusRow: Sendable, Hashable, Identifiable {
    public enum Kind: String, Sendable, Hashable, CaseIterable {
        case folderSharing
        case display
        case guestAgent
    }

    public var kind: Kind
    public var name: String
    public var value: String
    public var isConfigured: Bool

    public var id: String { kind.rawValue }

    public init(kind: Kind, name: String, value: String, isConfigured: Bool) {
        self.kind = kind
        self.name = name
        self.value = value
        self.isConfigured = isConfigured
    }
}

/// Everything the confirmation sheet needs before it is allowed to write anything: the VM's
/// state, the current values, the exact plan, the guest OS (best effort) and the guest steps.
/// Pure value type, built from ``ProxmoxStore`` so hosted tests can cover the gating without
/// a network or Keychain.
public struct ProxmoxPreparationPreview: Sendable, Hashable {
    public var vm: ProxmoxVM
    public var config: ProxmoxVMConfig
    public var plan: ProxmoxVMConfigurationPlan
    public var osInfo: ProxmoxGuestAgentOSInfo?
    public var instructions: GuestFolderSharingInstructions

    public init(vm: ProxmoxVM, config: ProxmoxVMConfig, osInfo: ProxmoxGuestAgentOSInfo?) {
        self.vm = vm
        self.config = config
        self.plan = ProxmoxVMConfigurationPlan(config: config)
        self.osInfo = osInfo
        self.instructions = GuestFolderSharingInstructions(osInfo: osInfo, guestOS: config.guestOS)
    }

    /// True when no write and no power action are needed.
    public var isAlreadyConfigured: Bool { plan.isAlreadyConfigured }

    /// What happens after the configuration write: running and paused VMs get a full
    /// stop/start cycle (pending hardware changes are only guaranteed to apply after QEMU
    /// restarts), stopped VMs are started.
    public var powerAction: ProxmoxPowerAction {
        switch vm.status {
        case "running", "paused", "suspended": .reboot
        default: .start
        }
    }

    /// A running VM needs the restart warning in the confirmation.
    public var willReboot: Bool { !isAlreadyConfigured && powerAction == .reboot }

    /// Current values for the sheet's status grid.
    public var statusRows: [ProxmoxPreparationStatusRow] {
        let folderSharingValue: String
        switch config.folderSharingEnabled {
        case .some(true): folderSharingValue = "Enabled (foldersharing=1)"
        case .some(false): folderSharingValue = "Configured but turned off"
        case .none: folderSharingValue = "Not configured"
        }
        return [
            ProxmoxPreparationStatusRow(kind: .folderSharing, name: "Folder sharing",
                                        value: folderSharingValue,
                                        isConfigured: config.folderSharingEnabled == true),
            ProxmoxPreparationStatusRow(kind: .display, name: "Display",
                                        value: config.display.displayName,
                                        isConfigured: config.display.isSPICE),
            ProxmoxPreparationStatusRow(kind: .guestAgent, name: "Guest agent",
                                        value: config.agentEnabled ? "Enabled" : "Disabled",
                                        isConfigured: config.agentEnabled),
        ]
    }

    /// Title of the primary button; only meaningful when there are changes.
    public var applyButtonTitle: String {
        switch powerAction {
        case .reboot: "Apply & Restart"
        default: "Apply & Start"
        }
    }

    /// Exact confirmation text. A running VM is never rebooted silently: the sheet shows
    /// this before the button can be pressed.
    public var confirmationMessage: String {
        switch powerAction {
        case .reboot:
            vm.status == "running"
                ? "“\(vm.name)” will be shut down and started again so QEMU reloads the new display and SPICE settings. Save any unsaved work in the guest first."
                : "“\(vm.name)” is paused. It will be stopped and started again (the paused state is lost) so the new settings apply."
        default:
            "“\(vm.name)” is stopped and will be started."
        }
    }

    /// The permissions the token needs for the whole flow. Shown before applying so a 403 is
    /// expected and actionable rather than surprising.
    public static let requiredPermissionsNote =
        "This needs an API token with VM.Config.Options (Spice Enhancements), "
        + "VM.Config.HWType (display), VM.PowerMgmt (start/stop) and VM.GuestAgent.Audit "
        + "(optional guest OS detection) on this VM. The token needs them itself, not only "
        + "its user. The QEMU guest agent is not required for folder sharing."

    public var permissionNote: String { Self.requiredPermissionsNote }
}

/// The outcome of a completed preparation, including the guest instructions shown afterwards.
public struct ProxmoxPreparationResult: Sendable, Hashable {
    public var vm: ProxmoxVM
    /// True when nothing had to be written or rebooted.
    public var alreadyConfigured: Bool
    /// Exact settings that were written; empty when ``alreadyConfigured``.
    public var changedSettings: [ProxmoxVMConfigChange]
    /// Power action performed after the write, if any.
    public var powerAction: ProxmoxPowerAction?
    /// Power state observed at the end of the flow.
    public var finalStatus: String
    public var osInfo: ProxmoxGuestAgentOSInfo?
    public var instructions: GuestFolderSharingInstructions
    /// Non-fatal remarks (paused-resume caveat, guest agent still starting, …).
    public var notes: [String]

    public init(vm: ProxmoxVM, alreadyConfigured: Bool,
                changedSettings: [ProxmoxVMConfigChange], powerAction: ProxmoxPowerAction?,
                finalStatus: String, osInfo: ProxmoxGuestAgentOSInfo?,
                instructions: GuestFolderSharingInstructions, notes: [String]) {
        self.vm = vm
        self.alreadyConfigured = alreadyConfigured
        self.changedSettings = changedSettings
        self.powerAction = powerAction
        self.finalStatus = finalStatus
        self.osInfo = osInfo
        self.instructions = instructions
        self.notes = notes
    }

    /// One-line result for the sheet's header.
    public var summary: String {
        if alreadyConfigured {
            return "“\(vm.name)” was already configured for SPICE folder sharing."
        }
        let settings = changedSettings.map(\.setting.displayName).joined(separator: ", ")
        switch powerAction {
        case .reboot: return "Applied \(settings) and restarted “\(vm.name)” (full stop/start)."
        default: return "Applied \(settings) and started “\(vm.name)”."
        }
    }
}
