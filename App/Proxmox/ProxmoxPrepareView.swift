import AppKit
import SpiceKit
import SwiftUI

/// Confirmation + result sheet for the one-button Proxmox preparation.
///
/// Before applying it lists the current display/agent/folder-sharing state and every exact
/// configuration key that will change, and warns when a running VM must reboot. After success
/// it shows the guest-side steps for the detected OS with a Copy All button.
struct ProxmoxPrepareView: View {
    @State private var model: ProxmoxPrepareModel
    @State private var copyFeedback = false
    @Environment(\.dismiss) private var dismiss

    init(vm: ProxmoxVM, server: ProxmoxServer, store: ProxmoxStore) {
        _model = State(initialValue: ProxmoxPrepareModel(
            vm: vm,
            loadPreview: { try await store.previewPreparation(vm: vm, on: server) },
            applyPreparation: { try await store.prepareForFolderSharing(vm: vm, on: server) }))
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                content
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            footer
        }
        .frame(minWidth: 600, idealWidth: 660, minHeight: 520, idealHeight: 700)
        .accessibilityIdentifier("proxmoxPrepareSheet")
        .task { await model.loadIfNeeded() }
    }

    // MARK: Header / footer

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "wrench.and.screwdriver.fill")
                .font(.title2)
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Prepare “\(model.vm.name)” for folder sharing")
                    .font(.title3.weight(.semibold))
                Text("\(model.vm.vmid) · \(model.vm.node) · \(model.vm.status)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(20)
    }

    @ViewBuilder
    private var footer: some View {
        HStack(spacing: 12) {
            if model.isApplying {
                ProgressView().controlSize(.small)
                Text("Applying changes and waiting for the VM…")
                    .foregroundStyle(.secondary)
                Spacer()
            } else if let error = model.errorMessage {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Try Again") { Task { await model.load() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .help(error)
            } else if model.isLoading {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("proxmoxPrepareCancel")
            } else if model.isDone || model.isAlreadyConfigured {
                Button(copyFeedback ? "Copied" : "Copy All") { copyAll() }
                    .disabled(model.copyText == nil)
                    .accessibilityIdentifier("proxmoxPrepareCopyAll")
                Spacer()
                Button("Done") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("proxmoxPrepareDone")
            } else {
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("proxmoxPrepareCancel")
                Spacer()
                Button(model.applyButtonTitle ?? "Apply") { Task { await model.apply() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!model.canApply)
                    .accessibilityIdentifier("proxmoxPrepareApply")
            }
        }
        .padding(20)
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            VStack(spacing: 12) {
                ProgressView()
                Text("Reading the VM configuration…").foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, minHeight: 260)
            .accessibilityIdentifier("proxmoxPrepareLoading")
        case .failed(let message):
            failureView(message)
        case .ready, .applying, .done:
            detailView
        }
    }

    private func failureView(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("The VM couldn’t be prepared", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(.orange)
            Text(message)
                .textSelection(.enabled)
                .accessibilityIdentifier("proxmoxPrepareError")
            if let note = model.permissionNote {
                Text(note).font(.caption).foregroundStyle(.secondary)
            }
            Text("Nothing was changed if the error came before the confirmation. If the error appeared while applying, check the VM in Proxmox before trying again.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var detailView: some View {
        VStack(alignment: .leading, spacing: 20) {
            if model.isAlreadyConfigured {
                alreadyConfiguredBanner
            }
            if model.isDone {
                if let summary = model.summary {
                    successBanner(summary)
                }
                if !model.notes.isEmpty {
                    noteList(model.notes)
                }
                if !model.changes.isEmpty {
                    changesSection(title: "Applied changes")
                }
            } else {
                statusSection
                Text("The QEMU guest agent is optional and is not changed by this preparation. It is only used to detect the guest OS; clipboard and Send Files need spice-vdagent, and folder sharing needs spice-webdavd.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if model.isApplying {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Writing the configuration…").foregroundStyle(.secondary)
                    }
                } else if !model.changes.isEmpty {
                    changesSection(title: "Changes to apply")
                    confirmationSection
                }
            }
            if let instructions = model.instructions {
                Divider()
                instructionsSection(instructions)
            }
        }
    }

    private var alreadyConfiguredBanner: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .font(.title3)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("Already configured").font(.callout.weight(.semibold))
                Text("This VM already has Spice Enhancements → Folder Sharing and a SPICE display. Nothing will be changed or rebooted.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("proxmoxPrepareAlreadyConfigured")
    }

    private func successBanner(_ summary: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "checkmark.seal.fill")
                .font(.title3)
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            Text(summary).font(.callout)
        }
        .accessibilityIdentifier("proxmoxPrepareSuccess")
    }

    private func noteList(_ notes: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                Label {
                    Text(note).font(.caption)
                } icon: {
                    Image(systemName: "info.circle").font(.caption)
                }
                .foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("proxmoxPrepareNotes")
    }

    private var statusSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Current setup").font(.headline)
            ForEach(model.statusRows) { row in
                HStack(spacing: 8) {
                    Image(systemName: row.isConfigured ? "checkmark.circle.fill" : "xmark.circle")
                        .foregroundStyle(row.isConfigured ? .green : .orange)
                    Text(row.name)
                    Spacer()
                    Text(row.value)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("proxmoxPrepareStatus-\(row.kind.rawValue)")
            }
        }
        .accessibilityIdentifier("proxmoxPrepareStatus")
    }

    private func changesSection(title: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            ForEach(model.changes) { change in
                VStack(alignment: .leading, spacing: 3) {
                    Text(change.title).font(.callout.weight(.semibold))
                    Text("\(change.key): \(change.currentValue ?? "not set") → \(change.proposedValue)")
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                    Text(change.detail).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
        .accessibilityIdentifier("proxmoxPrepareChanges")
    }

    private var confirmationSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.showsRebootWarning {
                Label {
                    Text("“\(model.vm.name)” will reboot to apply these settings. Save unsaved work in the guest first: the reboot can lose it.")
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                }
                .font(.callout)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("proxmoxPrepareRebootWarning")
            }
            if let confirmation = model.confirmationMessage {
                Text(confirmation).font(.callout)
            }
            if let permissionNote = model.permissionNote {
                Text(permissionNote).font(.caption).foregroundStyle(.secondary)
            }
        }
        .accessibilityIdentifier("proxmoxPrepareConfirmation")
    }

    private func instructionsSection(_ instructions: GuestFolderSharingInstructions) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Label("Guest setup — \(instructions.detectedOSName)", systemImage: "terminal")
                    .font(.headline)
                Spacer()
                Button(copyFeedback ? "Copied" : "Copy All") { copyAll() }
                    .accessibilityIdentifier("proxmoxPrepareCopy")
            }
            Text("\(instructions.family.displayName) · \(instructions.isDetectedByGuestAgent ? "detected by the QEMU guest agent" : "not detected by the guest agent")")
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("proxmoxPrepareDetectedOS")
            if let version = instructions.osVersion, !version.isEmpty {
                Text("Version: \(version)").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(instructions.commands) { command in
                VStack(alignment: .leading, spacing: 3) {
                    Text(command.text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                    if let note = command.note {
                        Text(note).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Mount URL").font(.callout.weight(.semibold))
                Spacer()
                Text(instructions.mountURL)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
            }
            if !instructions.manualOnlyNotes.isEmpty {
                Text("What still needs manual action").font(.callout.weight(.semibold))
                ForEach(Array(instructions.manualOnlyNotes.enumerated()), id: \.offset) { _, note in
                    HStack(alignment: .top, spacing: 6) {
                        Text("•")
                        Text(note)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityIdentifier("proxmoxPrepareInstructions")
    }

    // MARK: Actions

    @MainActor
    private func copyAll() {
        guard let text = model.copyText else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        copyFeedback = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            copyFeedback = false
        }
    }
}
