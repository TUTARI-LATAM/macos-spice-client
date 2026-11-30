import Testing
@testable import Proxmox

@Suite("Proxmox VM configuration plan")
struct ProxmoxVMConfigurationPlanTests {
    private func config(ostype: String? = "l26", agent: String? = nil, vga: String? = "qxl",
                        spiceEnhancements: String? = nil,
                        digest: String? = nil) -> ProxmoxVMConfig {
        ProxmoxVMConfig(ostype: ostype, agentConfig: agent, vga: vga,
                        spiceEnhancements: spiceEnhancements, digest: digest)
    }

    @Test func absentSpiceEnhancementsAddsFolderSharingOnly() {
        let plan = ProxmoxVMConfigurationPlan(config: config(agent: "1"))
        #expect(plan.values == ["spice_enhancements": "foldersharing=1"])
        #expect(plan.changes.count == 1)
        #expect(plan.changes.first?.setting == .folderSharing)
        #expect(plan.changes.first?.key == "spice_enhancements")
        #expect(plan.changes.first?.currentValue == nil)
        #expect(plan.changes.first?.proposedValue == "foldersharing=1")
        #expect(plan.requiresReboot)
        #expect(!plan.isAlreadyConfigured)
    }

    @Test func existingSpiceEnhancementsKeysArePreserved() {
        let plan = ProxmoxVMConfigurationPlan(
            config: config(agent: "1", spiceEnhancements: "videostreaming=all"))
        #expect(plan.values["spice_enhancements"] == "videostreaming=all,foldersharing=1")
    }

    @Test func presentButDisabledFolderSharingIsReplacedInPlace() {
        let plan = ProxmoxVMConfigurationPlan(
            config: config(agent: "1", spiceEnhancements: "videostreaming=all,foldersharing=0"))
        #expect(plan.values["spice_enhancements"] == "videostreaming=all,foldersharing=1")
        #expect(plan.changes.first?.currentValue == "videostreaming=all,foldersharing=0")
    }

    @Test func folderSharingAlreadyEnabledIsACompleteNoOp() {
        let plan = ProxmoxVMConfigurationPlan(
            config: config(agent: "1", vga: "qxl2",
                           spiceEnhancements: "foldersharing=1,videostreaming=all"))
        #expect(plan.values.isEmpty)
        #expect(plan.changes.isEmpty)
        #expect(plan.isAlreadyConfigured)
        #expect(!plan.requiresReboot, "An empty plan must never ask for a reboot")
    }

    @Test func qxlVariantsArePreservedAndOtherDisplaysAreSwitched() {
        for vga in ["qxl", "qxl2", "qxl3", "qxl4", "qxl,memory=64"] {
            let plan = ProxmoxVMConfigurationPlan(config: config(agent: "1", vga: vga))
            #expect(!plan.values.keys.contains("vga"), "\(vga) is already the SPICE display")
        }
        for vga in [nil, "std", "cirrus", "virtio", "std,memory=32", "none"] {
            let plan = ProxmoxVMConfigurationPlan(config: config(agent: "1", vga: vga))
            #expect(plan.values["vga"] == "qxl", "\(vga ?? "nil") must become qxl")
            let change = plan.changes.first { $0.setting == .display }
            #expect(change?.currentValue == vga)
            #expect(change?.proposedValue == "qxl")
        }
    }

    @Test func guestAgentIsNotForcedByFolderSharingPreparation() {
        for agent in [nil, "0", "0,fstrim_cloned_disks=1", "enabled=0,freeze-fs=1"] {
            let plan = ProxmoxVMConfigurationPlan(config: config(agent: agent))
            #expect(plan.values["agent"] == nil,
                    "QEMU guest agent is optional and must not be required for folder sharing")
            #expect(!plan.changes.contains { $0.setting == .guestAgent })
        }
    }

    @Test func planOnlyTouchesTheTwoSupportedKeys() {
        let plan = ProxmoxVMConfigurationPlan(
            config: config(ostype: "win11", agent: "0", vga: "std",
                           spiceEnhancements: "videostreaming=all"))
        #expect(Set(plan.values.keys) == ["spice_enhancements", "vga"])
        #expect(!plan.values.keys.contains("agent"), "QEMU agent is optional, not required")
        #expect(!plan.values.keys.contains("ostype"))
        #expect(!plan.values.keys.contains("net0"))
        #expect(!plan.values.keys.contains("scsi0"))
        #expect(plan.requiresReboot)
    }

    @Test func changesAreOrderedAndDescribedForTheSheet() {
        let plan = ProxmoxVMConfigurationPlan(
            config: config(agent: "0", vga: "std", spiceEnhancements: nil))
        #expect(plan.changes.map(\.setting) == [.folderSharing, .display])
        #expect(plan.changes.map(\.key) == ["spice_enhancements", "vga"])
        for change in plan.changes {
            #expect(!change.title.isEmpty)
            #expect(!change.detail.isEmpty)
            #expect(!change.id.isEmpty)
        }
    }
}
