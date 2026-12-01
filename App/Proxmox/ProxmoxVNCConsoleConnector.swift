import Foundation
import SpiceKit
import VNC

/// Opens native VNC console sessions for one Proxmox VM.
///
/// Every ``openSession(clipboardEnabled:)`` call fetches a **fresh** `vncproxy` ticket
/// (Proxmox VNC tickets are short-lived and single-use), wraps the API session's own
/// WebSocket task — and therefore the API's TLS trust policy — and returns a VNC session
/// adapter. Tickets/passwords live only in the local `proxy` value and the VNC
/// configuration for the lifetime of the session; they are never logged or persisted.
@MainActor
final class ProxmoxVNCConsoleConnector: VNCConsoleConnector {
    private let store: ProxmoxStore
    private let vm: ProxmoxVM
    private let server: ProxmoxServer

    let title: String
    let endpointDescription: String

    init(store: ProxmoxStore, vm: ProxmoxVM, server: ProxmoxServer) {
        self.store = store
        self.vm = vm
        self.server = server
        title = vm.name
        endpointDescription = "\(server.host):\(server.port) · VNC \(vm.vmid)"
    }

    func openSession(clipboardEnabled: Bool) async throws -> any VNCConsoleSession {
        let client = try store.client(for: server)
        let proxy = try await client.vncProxy(node: vm.node, vmid: vm.vmid)
        let stream = try client.makeVNCWebSocketStream(node: vm.node, vmid: vm.vmid, proxy: proxy)
        let configuration = VNCConfiguration(password: proxy.vncPassword,
                                             clipboardEnabled: clipboardEnabled)
        let session = VNCSession(configuration: configuration, stream: stream)
        return VNCConsoleSessionAdapter(session: session)
    }
}
