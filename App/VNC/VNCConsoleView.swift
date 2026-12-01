import AppKit
import SwiftUI

/// Window content for one native VNC console: the RFB display plus connection state and
/// the VNC-specific toolbar (clipboard, reconnect, close).
struct VNCConsoleView: View {
    @Bindable var model: VNCConsoleModel
    let closeWindow: () -> Void

    var body: some View {
        ZStack {
            Color.black
            VNCViewRepresentable(model: model)
            overlay
        }
        .frame(minWidth: 320, minHeight: 240)
        .navigationTitle(model.title)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Text(model.endpointDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help("Native VNC (RFB) console through the Proxmox vncwebsocket endpoint")
                    .accessibilityLabel("VNC endpoint")
            }
            ToolbarItemGroup(placement: .primaryAction) {
                clipboardMenu
                Button {
                    model.reconnect()
                } label: {
                    Label("Reconnect", systemImage: "arrow.clockwise")
                }
                .help("Open a new VNC session with a fresh ticket")
                .disabled(model.phase == .connecting)
                .accessibilityIdentifier("vncReconnect")
                Button {
                    closeWindow()
                } label: {
                    Label("Close", systemImage: "xmark.circle")
                }
                .help("Close this VNC console window and disconnect")
                .accessibilityIdentifier("vncClose")
            }
        }
        .alert("VNC", isPresented: Binding(
            get: { model.inputError != nil },
            set: { if !$0 { model.inputError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.inputError ?? "")
        }
    }

    @ViewBuilder
    private var clipboardMenu: some View {
        Menu {
            Toggle("Share Clipboard (text only)", isOn: $model.clipboardEnabled)
            Text("Status: \(model.clipboardState.title)")
            Divider()
            Text("VNC clipboard needs Proxmox vga: <display>,clipboard=vnc and spice-vdagent in the guest. While this window is active, the virtual machine can read your Mac clipboard. Images are not shared.")
                .font(.caption)
        } label: {
            Label("Clipboard", systemImage: model.clipboardState.symbol)
        }
        .help("Share plain text between this Mac and the guest while this window is active")
        .accessibilityIdentifier("vncClipboardMenu")
    }

    @ViewBuilder
    private var overlay: some View {
        switch model.phase {
        case .idle, .connected:
            EmptyView()
        case .connecting:
            ProgressView("Connecting to VNC console…")
                .controlSize(.large)
                .padding(24)
                .glassEffect(in: .rect(cornerRadius: 16))
        case let .ended(message):
            endedOverlay(message)
        }
    }

    private func endedOverlay(_ message: String?) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "bolt.horizontal.circle")
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("VNC console disconnected")
                .font(.title3.weight(.semibold))
            if let message, !message.isEmpty {
                Text(message)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
            }
            HStack {
                Button("Reconnect") { model.reconnect() }
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("vncReconnectOverlay")
                Button("Close") { closeWindow() }
            }
        }
        .padding(28)
        .glassEffect(in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
    }
}

/// Hosts the AppKit display view; the model owns input and framebuffer state.
private struct VNCViewRepresentable: NSViewRepresentable {
    let model: VNCConsoleModel

    func makeNSView(context: Context) -> VNCView {
        let view = VNCView(model: model)
        model.attach(displayView: view)
        return view
    }

    func updateNSView(_ nsView: VNCView, context: Context) {}
}
