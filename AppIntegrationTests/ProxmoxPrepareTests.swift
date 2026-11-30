import Foundation
import SpiceKit
import Testing
@testable import SpiceClient

/// Hosted tests for the one-button Proxmox preparation sheet: the model's phase gating, the
/// confirmation text, the "already configured" case and the guest instructions. No network,
/// Keychain, Proxmox server or real guest is involved; the preview/apply closures are fakes.
@MainActor
struct ProxmoxPrepareModelTests {
    private let ubuntuInfo = ProxmoxGuestAgentOSInfo(
        id: "ubuntu", name: "Ubuntu", prettyName: "Ubuntu 24.04.1 LTS",
        version: "24.04.1 LTS", kernelRelease: "6.8.0-45-generic", machine: "x86_64")

    @MainActor
    private final class CallCounter {
        var loads = 0
        var applies = 0
    }

    private func makeVM(status: String = "running") -> ProxmoxVM {
        ProxmoxVM(vmid: 101, name: "kali-lab", node: "pve1", status: status)
    }

    private func makeConfig(agent: String? = "0", vga: String? = "std",
                            enhancements: String? = nil, ostype: String? = "l26") -> ProxmoxVMConfig {
        ProxmoxVMConfig(ostype: ostype, agentConfig: agent, vga: vga,
                        spiceEnhancements: enhancements)
    }

    private func makePreview(status: String = "running", agent: String? = "0",
                             vga: String? = "std", enhancements: String? = nil,
                             ostype: String? = "l26",
                             osInfo: ProxmoxGuestAgentOSInfo?) -> ProxmoxPreparationPreview {
        ProxmoxPreparationPreview(vm: makeVM(status: status),
                                  config: makeConfig(agent: agent, vga: vga,
                                                     enhancements: enhancements, ostype: ostype),
                                  osInfo: osInfo)
    }

    private func makeResult(from preview: ProxmoxPreparationPreview) -> ProxmoxPreparationResult {
        ProxmoxPreparationResult(vm: preview.vm,
                                 alreadyConfigured: preview.isAlreadyConfigured,
                                 changedSettings: preview.plan.changes,
                                 powerAction: preview.powerAction,
                                 finalStatus: "running",
                                 osInfo: preview.osInfo,
                                 instructions: preview.instructions,
                                 notes: [])
    }

    // MARK: Preview + gating

    @Test func previewGatesApplyAndWarnsBeforeReboot() async {
        let preview = makePreview(status: "running", osInfo: ubuntuInfo)
        let counter = CallCounter()
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { counter.loads += 1; return preview },
            applyPreparation: { counter.applies += 1; return self.makeResult(from: preview) })

        await model.loadIfNeeded()

        #expect(model.phase == .ready)
        #expect(model.canApply)
        #expect(model.showsRebootWarning)
        #expect(model.applyButtonTitle == "Apply & Restart")
        #expect(model.confirmationMessage?.contains("shut down and started") == true)
        #expect(model.changes.count == 2)
        #expect(model.instructions?.family == .debian)
        #expect(counter.applies == 0)

        // SwiftUI's `.task` calls this on every appearance; only one fetch may happen.
        await model.loadIfNeeded()
        #expect(counter.loads == 1)
    }

    @Test func stoppedVMIsStartedNotRebooted() async {
        let preview = makePreview(status: "stopped", osInfo: ubuntuInfo)
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { preview },
            applyPreparation: { self.makeResult(from: preview) })

        await model.loadIfNeeded()

        #expect(model.canApply)
        #expect(!model.showsRebootWarning)
        #expect(model.applyButtonTitle == "Apply & Start")
        #expect(model.confirmationMessage?.contains("started") == true)
    }

    @Test func pausedVMIsRestartedAndWarnsThatPausedStateIsLost() async {
        let preview = makePreview(status: "paused", osInfo: ubuntuInfo)
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { preview },
            applyPreparation: { self.makeResult(from: preview) })

        await model.loadIfNeeded()

        #expect(model.canApply)
        #expect(model.applyButtonTitle == "Apply & Restart")
        #expect(model.confirmationMessage?.contains("paused") == true)
        #expect(model.confirmationMessage?.contains("stopped and started") == true)
    }

    @Test func alreadyConfiguredVMOffersNoWriteAndNeverApplies() async {
        let preview = makePreview(status: "running", agent: "1", vga: "qxl2",
                                  enhancements: "foldersharing=1", osInfo: ubuntuInfo)
        let counter = CallCounter()
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { preview },
            applyPreparation: { counter.applies += 1; return self.makeResult(from: preview) })

        await model.loadIfNeeded()

        #expect(model.isAlreadyConfigured)
        #expect(!model.canApply)
        #expect(!model.showsRebootWarning)
        #expect(model.changes.isEmpty)
        #expect(model.copyText?.contains("spice-webdavd") == true)

        await model.apply()
        #expect(counter.applies == 0, "An already configured VM must not be written or rebooted")
        #expect(model.phase == .ready)
    }

    // MARK: Applying

    @Test func applyingRunsOnceAndShowsGuestInstructions() async {
        let preview = makePreview(status: "running", osInfo: ubuntuInfo)
        let counter = CallCounter()
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { preview },
            applyPreparation: {
                counter.applies += 1
                try await Task.sleep(for: .milliseconds(80))
                return self.makeResult(from: preview)
            })

        await model.loadIfNeeded()
        #expect(model.canApply)

        let task = Task { await model.apply() }
        for _ in 0..<200 where !model.isApplying {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.isApplying)
        #expect(!model.canApply, "A second press while applying must be ignored")
        await model.apply()
        await task.value

        #expect(counter.applies == 1)
        #expect(model.phase == .done)
        #expect(model.result != nil)
        #expect(model.summary?.contains("Applied") == true)
        #expect(model.copyText?.contains("sudo apt install -y spice-webdavd") == true)
        #expect(model.copyText?.contains("What still needs manual action") == true)
    }

    // MARK: Failure and fallback

    @Test func loadFailureIsActionableAndRetryRecovers() async {
        let preview = makePreview(status: "running", osInfo: ubuntuInfo)
        let counter = CallCounter()
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: {
                counter.loads += 1
                if counter.loads == 1 {
                    throw ProxmoxPreparationError.cannotVerifyConfiguration(
                        reason: "The API token isn’t allowed (403)")
                }
                return preview
            },
            applyPreparation: { self.makeResult(from: preview) })

        await model.loadIfNeeded()

        guard case .failed(let message) = model.phase else {
            Issue.record("Expected the load failure to be surfaced")
            return
        }
        #expect(message.contains("VM.Audit"))
        #expect(!model.canApply)
        #expect(model.errorMessage?.contains("VM.Audit") == true)

        await model.load()
        #expect(model.phase == .ready)
        #expect(model.canApply)
        #expect(counter.loads == 2)
    }

    @Test func unknownGuestWithoutAgentShowsGenericLinuxAgentSetup() async {
        let preview = makePreview(status: "running", ostype: "l26", osInfo: nil)
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { preview },
            applyPreparation: { self.makeResult(from: preview) })

        await model.loadIfNeeded()

        #expect(model.instructions?.family == .unknown)
        #expect(model.instructions?.requiresGuestAgent == true)
        #expect(model.instructions?.detectedOSName.contains("Unknown") == true)
        #expect(model.copyText?.contains("qemu-guest-agent") == true)
    }

    @Test func windowsGuestIsReadOnlyGuidanceNotAWriteClaim() async {
        let info = ProxmoxGuestAgentOSInfo(id: "mswindows", name: "Microsoft Windows",
                                          prettyName: "Microsoft Windows Server 2022 Standard")
        let preview = makePreview(status: "running", ostype: "win11", osInfo: info)
        let model = ProxmoxPrepareModel(
            vm: preview.vm,
            loadPreview: { preview },
            applyPreparation: { self.makeResult(from: preview) })

        await model.loadIfNeeded()

        #expect(model.instructions?.family == .windows)
        let notes = model.instructions?.manualOnlyNotes.joined(separator: " ").lowercased() ?? ""
        #expect(notes.contains("lock"))
        #expect(notes.contains("read-only"))
        #expect(model.copyText?.contains("Get-Service WebClient") == true)
    }
}

/// The built-in Help must mention the one-button preparation and must not promise Windows
/// write support or exact commands without the guest agent.
@MainActor
struct ProxmoxPrepareHelpTests {
    @Test func helpFolderSharingSectionExplainsPreparationAndGuestLimits() throws {
        let sharing = try #require(ClientHelpContent.topics.first { $0.id == "sharing" })
        let section = try #require(sharing.sections.first { $0.title == "Folder sharing" })
        let text = section.text.lowercased()
        #expect(text.contains("prepare"))
        #expect(text.contains("stop/start") || text.contains("restart"))
        #expect(section.text.contains("spice-webdavd"))
        #expect(text.contains("guest agent"))
        #expect(text.contains("windows"))
        #expect(text.contains("lock"))
        #expect(section.text.contains("VM.Config.Options") || text.contains("api token"))
    }

    @Test func proxmoxHelpTopicMentionsPreparationPermissions() throws {
        let proxmox = try #require(ClientHelpContent.topics.first { $0.id == "proxmox" })
        let text = proxmox.visibleSections.map(\.text).joined(separator: " ").lowercased()
        #expect(text.contains("folder sharing"))
        #expect(text.contains("vm.config.options") || text.contains("prepare"))
    }
}
