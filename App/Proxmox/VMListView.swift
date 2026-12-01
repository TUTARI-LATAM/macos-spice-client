import AppKit
import SpiceKit
import SwiftUI

/// "Virtual Machines" window: VMs of every configured Proxmox server, with power actions
/// and one-click connect (no .vv download needed).
struct VMListView: View {
    @Bindable var store: ProxmoxStore
    @State private var vms: [UUID: [ProxmoxVM]] = [:]
    @State private var errors: [UUID: String] = [:]
    /// Errors from Connect/power actions; kept until the next action (reloads don't clear them).
    @State private var actionError: String?
    /// VM configuration warnings from the last Connect. Non-blocking: the session was opened.
    @State private var configNotice: ConfigNotice?
    /// A refresh was requested while one was running: run once more afterwards.
    @State private var reloadAgain = false
    /// Servers whose list has been fetched at least once.
    @State private var loaded: Set<UUID> = []
    @State private var busy: Set<String> = []
    @State private var loading = false
    /// VM whose "Prepare for folder sharing" sheet is open.
    @State private var prepareTarget: PrepareTarget?

    var body: some View {
        Group {
            if store.servers.isEmpty {
                ContentUnavailableView {
                    Label("No Proxmox Servers", systemImage: "server.rack")
                } description: {
                    Text("Add a Proxmox server with an API token to start, stop and connect to virtual machines from here.")
                } actions: {
                    Button("Open Settings…") { MainWindowController.shared.showSettings(tab: 1) }
                }
            } else {
                List {
                    if let actionError {
                        Label(actionError, systemImage: "exclamationmark.octagon").foregroundStyle(.red)
                    }
                    if let configNotice {
                        configWarningSection(configNotice)
                    }
                    ForEach(store.servers) { server in
                        Section(server.name) {
                            if let error = errors[server.id] {
                                Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                            } else if !loaded.contains(server.id) {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text("Loading…").foregroundStyle(.secondary)
                                }
                            } else if vms[server.id]?.isEmpty ?? true {
                                Label("No virtual machines are visible to this API token. Give the token (not only its user) VM.Audit, VM.PowerMgmt and VM.Console, e.g. the PVEVMUser role on /vms, or turn off its privilege separation.",
                                      systemImage: "eye.slash")
                                    .foregroundStyle(.secondary)
                            }
                            ForEach(vms[server.id] ?? []) { vm in
                                row(vm, server: server)
                            }
                        }
                    }
                }
            }
        }
        .frame(minWidth: 460, minHeight: 360)
        .toolbar {
            Button { Task { await reload() } } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                .disabled(loading)
                .keyboardShortcut("r")
        }
        .task { await reload() }
        .task {
            // Keep states fresh while the window is open.
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                await reload()
            }
        }
        .sheet(item: $prepareTarget, onDismiss: { Task { await reload() } }) { target in
            ProxmoxPrepareView(vm: target.vm, server: target.server, store: store)
        }
    }

    private func row(_ vm: ProxmoxVM, server: ProxmoxServer) -> some View {
        HStack {
            Circle()
                .fill(vm.isRunning ? Color.green : vm.isPaused ? .orange : .secondary)
                .frame(width: 8, height: 8)
                .accessibilityLabel(vm.status)
            VStack(alignment: .leading) {
                Text(vm.name)
                Text(secondaryText(vm, server: server))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if busy.contains(vm.id) {
                ProgressView().controlSize(.small).accessibilityLabel("Working")
            }
            Button(vm.isRunning ? "Connect" : vm.isPaused ? "Resume & Connect" : "Start & Connect") { connect(vm, server) }
                .disabled(busy.contains(vm.id))
                .help("Open the SPICE console; choose VNC from the display menu")
                .accessibilityHint(Text("Opens \(vm.name) in a new SPICE window. The display menu also opens a native VNC console."))
            Button { prepareTarget = PrepareTarget(vm: vm, server: server) } label: {
                Image(systemName: "wrench.and.screwdriver")
                    .frame(width: 22)
            }
            .buttonStyle(.borderless)
            .disabled(busy.contains(vm.id))
            .help("Prepare this VM for SPICE folder sharing")
            .accessibilityLabel(Text("Prepare \(vm.name) for SPICE folder sharing"))
            .accessibilityHint(Text("Shows the changes needed for folder sharing and the guest steps"))
            .accessibilityIdentifier("proxmoxPrepare-\(vm.id)")
            Menu {
                consoleItems(vm, server: server)
            } label: {
                Image(systemName: "display")
                    .frame(width: 22)
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(busy.contains(vm.id))
            .help("Console: open SPICE or native VNC")
            .accessibilityLabel(Text("Console options for \(vm.name)"))
            .accessibilityIdentifier("proxmoxConsole-\(vm.id)")
            Menu {
                powerItems(vm, server: server)
            } label: {
                Image(systemName: "power")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .disabled(busy.contains(vm.id))
            .help("Power")
            .accessibilityLabel(Text("Power options for \(vm.name)"))
        }
        .contextMenu {
            consoleItems(vm, server: server)
            Divider()
            Button { prepareTarget = PrepareTarget(vm: vm, server: server) } label: {
                Label("Prepare for SPICE Folder Sharing…", systemImage: "wrench.and.screwdriver")
            }
            Divider()
            powerItems(vm, server: server)
        }
    }

    /// VM id/node/status plus the known display type and which console it favours.
    private func secondaryText(_ vm: ProxmoxVM, server: ProxmoxServer) -> String {
        var parts = ["\(vm.vmid)", vm.node, vm.status]
        if let display = store.display(for: vm, on: server) {
            parts.append(display.displayName)
            if display.prefersVNCConsole { parts.append("VNC recommended") }
            else if display.isSPICE { parts.append("SPICE recommended") }
        }
        return parts.joined(separator: " · ")
    }

    /// Console actions for a VM. Proxmox's display adapter decides which backend is the
    /// sensible default (QXL→SPICE, VirtIO-GPU/standard VGA/Cirrus/VMware→VNC), but both
    /// actions stay available; the native VNC console is useful as a fallback or a
    /// comparison even for a SPICE VM.
    @ViewBuilder
    private func consoleItems(_ vm: ProxmoxVM, server: ProxmoxServer) -> some View {
        let display = store.display(for: vm, on: server)
        Button { connect(vm, server) } label: {
            Label(display?.isSPICE == true ? String(localized: "Open SPICE Console (recommended)")
                                           : String(localized: "Open SPICE Console"),
                  systemImage: "display")
        }
        Button { connectVNC(vm, server) } label: {
            Label(display?.prefersVNCConsole == true ? String(localized: "Open VNC Console (recommended)")
                                                     : String(localized: "Open VNC Console"),
                  systemImage: "display")
        }
        if let display {
            Text("Display: \(display.displayName)")
        }
    }

    @ViewBuilder
    private func powerItems(_ vm: ProxmoxVM, server: ProxmoxServer) -> some View {
        let actions: [ProxmoxPowerAction] = vm.isRunning
            ? [.shutdown, .reboot, .suspend, .reset, .stop]
            : vm.isPaused ? [.resume, .stop] : [.start]
        ForEach(actions, id: \.self) { action in
            Button { run(action, vm, server) } label: { Label(action.title, systemImage: action.symbol) }
        }
    }

    /// One refresh at a time (a request during a refresh runs once more afterwards). The
    /// list is shown as soon as it arrives; paused states are filled in afterwards.
    private func reload() async {
        guard !loading else {
            reloadAgain = true
            return
        }
        loading = true
        defer { loading = false }
        repeat {
            reloadAgain = false
            for server in store.servers {
                do {
                    let client = try store.client(for: server)
                    let list = try await client.virtualMachines()
                    vms[server.id] = list
                    errors[server.id] = nil
                    loaded.insert(server.id)
                    let detailed = await client.withDetailedStates(list)
                    vms[server.id] = detailed
                    await store.loadDisplayTypes(for: detailed, on: server)
                } catch {
                    errors[server.id] = (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
                    loaded.insert(server.id)
                }
            }
        } while reloadAgain
    }

    /// Dismissible, non-blocking notice: the console already opened, these are Proxmox
    /// configuration hints (guest agent, display, disc image, OS mismatch).
    private func configWarningSection(_ notice: ConfigNotice) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Check “\(notice.vmName)”", systemImage: "exclamationmark.triangle.fill")
                        .font(.headline)
                        .foregroundStyle(.orange)
                        .accessibilityLabel("Proxmox configuration warnings for \(notice.vmName)")
                    Spacer()
                    Button("Dismiss") { configNotice = nil }
                        .accessibilityHint("Hides these warnings for the last connection")
                }
                ForEach(Array(notice.warnings.enumerated()), id: \.offset) { _, warning in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(warning.title).font(.callout.weight(.semibold))
                        Text(warning.message).font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
                Text("The session was opened anyway. These are recommendations, not connection errors.")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 2)
        }
    }

    private func connect(_ vm: ProxmoxVM, _ server: ProxmoxServer) {
        busy.insert(vm.id)
        actionError = nil
        Task {
            defer { busy.remove(vm.id) }
            do {
                let warnings = try await store.connect(to: vm, on: server)
                configNotice = warnings.isEmpty ? nil : ConfigNotice(vmName: vm.name, warnings: warnings)
            } catch {
                actionError = "\(vm.name): " + ((error as? any LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            await reload()
        }
    }

    /// Opens the native VNC console (RFB through Proxmox `vncproxy`/`vncwebsocket`).
    /// Display warnings are filtered by the store: SPICE-only warnings do not apply.
    private func connectVNC(_ vm: ProxmoxVM, _ server: ProxmoxServer) {
        busy.insert(vm.id)
        actionError = nil
        Task {
            defer { busy.remove(vm.id) }
            do {
                let warnings = try await store.openVNCConsole(vm: vm, on: server)
                configNotice = warnings.isEmpty ? nil : ConfigNotice(vmName: vm.name, warnings: warnings)
            } catch {
                actionError = "\(vm.name): " + ((error as? any LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            await reload()
        }
    }

    private struct ConfigNotice: Equatable {
        var vmName: String
        var warnings: [ProxmoxConfigWarning]
    }

    /// Identifiable target for the preparation sheet; the server travels with the VM so the
    /// sheet never has to re-resolve it from a host name.
    private struct PrepareTarget: Identifiable {
        var vm: ProxmoxVM
        var server: ProxmoxServer
        var id: String { vm.id }
    }

    private func run(_ action: ProxmoxPowerAction, _ vm: ProxmoxVM, _ server: ProxmoxServer) {
        guard ProxmoxStore.confirm(action, vmName: vm.name) else { return }
        busy.insert(vm.id)
        actionError = nil
        Task {
            defer { busy.remove(vm.id) }
            do {
                try await store.client(for: server).perform(action, node: vm.node, vmid: vm.vmid)
                try? await Task.sleep(for: .seconds(2))
            } catch {
                actionError = "\(vm.name): " + ((error as? any LocalizedError)?.errorDescription ?? error.localizedDescription)
            }
            await reload()
        }
    }
}
