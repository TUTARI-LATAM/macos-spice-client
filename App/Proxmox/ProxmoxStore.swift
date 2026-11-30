import AppKit
import Observation
import SpiceKit
import os

/// Proxmox servers the user added (API tokens in the Keychain) and the actions built on
/// them: power control, VM list, connecting without a downloaded `.vv`.
@MainActor
@Observable
final class ProxmoxStore {
    static let shared = ProxmoxStore()

    private(set) var servers: [ProxmoxServer] = []
    /// Host to prefill when the user is sent to Settings from a session's Power menu.
    var pendingHost: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var learnedCAs: [String: String] = [:]
    @ObservationIgnored private let log = Logger(subsystem: "com.pawelwiecaszek.spiceclient", category: "proxmox")

    private enum Keys {
        static let servers = "proxmoxServers"
        static let clusterCAs = "proxmoxClusterCAs"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Keys.servers),
           let decoded = try? JSONDecoder().decode([ProxmoxServer].self, from: data) {
            servers = decoded
        }
        learnedCAs = defaults.dictionary(forKey: Keys.clusterCAs) as? [String: String] ?? [:]
    }

    // MARK: Servers

    func server(forHost host: String) -> ProxmoxServer? {
        servers.first { $0.host.caseInsensitiveCompare(host) == .orderedSame }
    }

    /// Adds or replaces a server; `secret` (when given) goes to the Keychain.
    func save(_ server: ProxmoxServer, secret: String?) throws {
        var server = server
        if server.clusterCAPEM == nil { server.clusterCAPEM = learnedCAs[server.host.lowercased()] }
        if let secret { try ProxmoxKeychain.save(secret: secret, for: server.id) }
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
        persist()
    }

    func remove(_ server: ProxmoxServer) {
        ProxmoxKeychain.delete(for: server.id)
        servers.removeAll { $0.id == server.id }
        persist()
    }

    func client(for server: ProxmoxServer) throws -> ProxmoxClient {
        guard let secret = ProxmoxKeychain.secret(for: server.id) else {
            throw ProxmoxError.invalidConfiguration(String(localized: "no API token secret saved"))
        }
        return try ProxmoxClient(server: server, secret: secret)
    }

    /// Remembers the cluster CA from a `.vv` that was fetched over an already verified API
    /// connection (never from a downloaded file: that could plant a CA for the API host).
    private func learn(from profile: ConnectionProfile) {
        guard let ref = ProxmoxVMRef(profile: profile), let ca = profile.caPEM else { return }
        let host = ref.apiHost.lowercased()
        guard learnedCAs[host] != ca else { return }
        learnedCAs[host] = ca
        defaults.set(learnedCAs, forKey: Keys.clusterCAs)
        if var server = server(forHost: host), server.clusterCAPEM != ca {
            server.clusterCAPEM = ca
            try? save(server, secret: nil)
        }
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(servers) { defaults.set(data, forKey: Keys.servers) }
    }

    // MARK: Actions

    /// Starts the VM if needed, fetches a fresh SPICE connection file and opens a session.
    ///
    /// The VM's `/config` is read first (best effort) so the caller can warn about a disabled
    /// guest agent, a non-SPICE display or a problematic disc image. Those warnings never block
    /// the connection (AGENTS.md §7d).
    func connect(to vm: ProxmoxVM, on server: ProxmoxServer) async throws -> [ProxmoxConfigWarning] {
        let client = try client(for: server)
        let config = try? await client.vmConfig(node: vm.node, vmid: vm.vmid)
        if config == nil {
            log.debug("could not read the VM configuration; opening the console without config warnings")
        }
        if !vm.isRunning {
            let wake: ProxmoxPowerAction = vm.isPaused ? .resume : .start
            try await client.perform(wake, node: vm.node, vmid: vm.vmid)
            try await waitUntilRunning(client, node: vm.node, vmid: vm.vmid)
        }
        // Fetch the ticket last: Proxmox tickets expire in about 30 seconds.
        let profile = try await connectionProfile(client, node: vm.node, vmid: vm.vmid)
        SessionWindowManager.shared.openSession(profile, guestOS: config?.guestOS)
        return config.map(ProxmoxConfigWarning.warnings(for:)) ?? []
    }

    /// A fresh connection (new one-time ticket) for a VM a session was showing, used to
    /// reconnect (M8). Fails with `.notRunning` when the VM is off or paused, so the session
    /// stops retrying and offers to start it instead.
    func reconnectProfile(for ref: ProxmoxVMRef) async throws -> ConnectionProfile {
        guard let server = server(forHost: ref.apiHost) else { throw ReconnectError.noAPIAccess }
        let client = try client(for: server)
        let status = try await client.status(node: ref.node, vmid: ref.vmid)
        guard status == "running" else { throw ReconnectError.notRunning(status) }
        return try await connectionProfile(client, node: ref.node, vmid: ref.vmid)
    }

    enum ReconnectError: Error, Equatable {
        case noAPIAccess
        case notRunning(String)
    }

    private func connectionProfile(_ client: ProxmoxClient, node: String, vmid: Int) async throws -> ConnectionProfile {
        let text = try await client.spiceConnectionFile(node: node, vmid: vmid)
        let file = try VVFileParser.parse(text)
        learn(from: file.profile)
        return file.profile
    }

    func perform(_ action: ProxmoxPowerAction, on ref: ProxmoxVMRef) async throws {
        guard let server = server(forHost: ref.apiHost) else { throw ProxmoxError.invalidConfiguration("no server") }
        try await client(for: server).perform(action, node: ref.node, vmid: ref.vmid)
    }

    private func waitUntilRunning(_ client: ProxmoxClient, node: String, vmid: Int) async throws {
        for _ in 0..<60 {
            if try await client.status(node: node, vmid: vmid) == "running" { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw ProxmoxError.http(status: 0, message: String(localized: "the VM didn’t start within a minute"))
    }

    // MARK: Folder-sharing preparation

    /// Reads the VM's current configuration and guest OS without changing anything, for the
    /// "Prepare for folder sharing" confirmation sheet. Reading `current` values (instead of
    /// pending ones) is what lets the sheet say exactly what is still missing after a previous
    /// attempt that was never followed by a restart.
    func previewPreparation(vm: ProxmoxVM, on server: ProxmoxServer)
        async throws -> ProxmoxPreparationPreview {
        let client = try client(for: server)
        let config = try await readableConfiguration(client, node: vm.node, vmid: vm.vmid)
        var current = vm
        current.status = (try? await client.status(node: vm.node, vmid: vm.vmid)) ?? vm.status
        let osInfo = await client.guestOSInfo(node: vm.node, vmid: vm.vmid)
        return ProxmoxPreparationPreview(vm: current, config: config, osInfo: osInfo)
    }

    /// The one-button preparation: writes the plan's configuration values, then restarts the
    /// VM (running), starts it (stopped) or resumes it (paused), and finally detects the guest
    /// OS for the manual guest-side steps.
    ///
    /// The caller is responsible for showing the confirmation first; this method never asks.
    /// A failed configuration write is reported before any power action is taken.
    func prepareForFolderSharing(vm: ProxmoxVM, on server: ProxmoxServer)
        async throws -> ProxmoxPreparationResult {
        let client = try client(for: server)
        let config = try await readableConfiguration(client, node: vm.node, vmid: vm.vmid)
        let plan = ProxmoxVMConfigurationPlan(config: config)
        var current = vm
        current.status = (try? await client.status(node: vm.node, vmid: vm.vmid)) ?? vm.status

        if plan.isAlreadyConfigured {
            let osInfo = await client.guestOSInfo(node: vm.node, vmid: vm.vmid)
            return ProxmoxPreparationResult(
                vm: current, alreadyConfigured: true, changedSettings: [], powerAction: nil,
                finalStatus: current.status, osInfo: osInfo,
                instructions: GuestFolderSharingInstructions(osInfo: osInfo,
                                                             guestOS: config.guestOS),
                notes: [])
        }

        // A token without VM.Config.Options / VM.Config.HWType fails here, before any reboot.
        try await client.updateVMConfig(node: vm.node, vmid: vm.vmid, values: plan.values,
                                        digest: config.digest)

        var powerAction: ProxmoxPowerAction
        var notes: [String] = []
        switch current.status {
        case "running":
            powerAction = .reboot
            let before = try? await client.statusDetail(node: vm.node, vmid: vm.vmid)
            try await client.perform(.reboot, node: vm.node, vmid: vm.vmid)
            try await waitAfterRestart(client, node: vm.node, vmid: vm.vmid,
                                       previousUptime: before?.uptime)
        case "paused", "suspended":
            powerAction = .resume
            try await client.perform(.resume, node: vm.node, vmid: vm.vmid)
            try await waitForRunningState(client, node: vm.node, vmid: vm.vmid)
            notes.append(String(localized: "The paused VM was resumed. The new display and folder-sharing settings take effect the next time the guest restarts, so reboot it in Proxmox when convenient."))
        default:
            powerAction = .start
            try await client.perform(.start, node: vm.node, vmid: vm.vmid)
            try await waitForRunningState(client, node: vm.node, vmid: vm.vmid)
        }

        let finalStatus = (try? await client.status(node: vm.node, vmid: vm.vmid)) ?? "running"
        let osInfo = await waitForGuestAgent(client, node: vm.node, vmid: vm.vmid)
        if osInfo == nil {
            notes.append(String(localized: "The QEMU guest agent didn’t answer within about 20 seconds, so the guest OS couldn’t be detected. The guest steps below are generic; open this panel again after the guest has finished starting to detect it."))
        }
        return ProxmoxPreparationResult(
            vm: current, alreadyConfigured: false, changedSettings: plan.changes,
            powerAction: powerAction, finalStatus: finalStatus, osInfo: osInfo,
            instructions: GuestFolderSharingInstructions(osInfo: osInfo, guestOS: config.guestOS),
            notes: notes)
    }

    /// Reads the configuration that is active now; a failure is reported as "cannot verify"
    /// rather than being treated as "nothing to change".
    private func readableConfiguration(_ client: ProxmoxClient, node: String, vmid: Int)
        async throws -> ProxmoxVMConfig {
        do {
            return try await client.vmConfig(node: node, vmid: vmid, current: true)
        } catch {
            throw ProxmoxPreparationError.cannotVerifyConfiguration(
                reason: error.errorDescription ?? error.localizedDescription)
        }
    }

    /// Waits after a graceful reboot. Accepted evidence, in order: a non-`running` state while
    /// the guest restarts, or a smaller `uptime` than before. Some guest-internal reboots keep
    /// QEMU (and its uptime) running; after 30 s of a continuously running VM the restart is
    /// treated as done instead of blocking the sheet indefinitely.
    private func waitAfterRestart(_ client: ProxmoxClient, node: String, vmid: Int,
                                  previousUptime: Int?) async throws {
        var sawNotRunning = false
        for attempt in 0..<120 {
            if let detail = try? await client.statusDetail(node: node, vmid: vmid) {
                if detail.status != "running" {
                    sawNotRunning = true
                } else if sawNotRunning {
                    return
                } else if let previousUptime, let uptime = detail.uptime, uptime < previousUptime {
                    return
                } else if attempt >= 30 {
                    return
                }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        throw ProxmoxPreparationError.didNotReachRunningState(
            reason: String(localized: "It didn’t report a running state within two minutes."))
    }

    private func waitForRunningState(_ client: ProxmoxClient, node: String, vmid: Int)
        async throws {
        for _ in 0..<120 {
            if try await client.status(node: node, vmid: vmid) == "running" { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw ProxmoxPreparationError.didNotReachRunningState(
            reason: String(localized: "It didn’t start within two minutes."))
    }

    /// Best-effort OS detection after the guest starts. The agent needs a few seconds after
    /// boot; the whole flow still succeeds without it, with generic guest instructions.
    private func waitForGuestAgent(_ client: ProxmoxClient, node: String, vmid: Int)
        async -> ProxmoxGuestAgentOSInfo? {
        for attempt in 0..<10 {
            if let info = await client.guestOSInfo(node: node, vmid: vmid) { return info }
            if attempt < 9 { try? await Task.sleep(for: .seconds(2)) }
        }
        return nil
    }

    /// Asks before actions that cut the guest off.
    static func confirm(_ action: ProxmoxPowerAction, vmName: String) -> Bool {
        guard action.isDestructive else { return true }
        let alert = NSAlert()
        alert.messageText = action == .reset
            ? String(localized: "Reset “\(vmName)”?")
            : String(localized: "Stop “\(vmName)”?")
        alert.informativeText = String(localized: "This is like pulling the power cord: unsaved work in the virtual machine is lost. Use Shut Down or Reboot to let the guest close cleanly.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: action == .reset ? String(localized: "Reset") : String(localized: "Stop"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        return alert.runModal() == .alertFirstButtonReturn
    }
}

extension ProxmoxPowerAction {
    var title: String {
        switch self {
        case .start: String(localized: "Start")
        case .shutdown: String(localized: "Shut Down")
        case .reboot: String(localized: "Reboot")
        case .reset: String(localized: "Reset…")
        case .stop: String(localized: "Stop…")
        case .suspend: String(localized: "Pause")
        case .resume: String(localized: "Resume")
        }
    }

    var symbol: String {
        switch self {
        case .start, .resume: "play.fill"
        case .shutdown: "power"
        case .reboot: "arrow.clockwise"
        case .reset: "arrow.counterclockwise.circle"
        case .stop: "stop.fill"
        case .suspend: "pause.fill"
        }
    }
}
