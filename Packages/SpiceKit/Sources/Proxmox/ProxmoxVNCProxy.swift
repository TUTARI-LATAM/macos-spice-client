import Foundation

/// The result of `POST /nodes/{node}/qemu/{vmid}/vncproxy` for the native VNC console.
///
/// `ticket` and `password` are one-time secrets, exactly like a SPICE ticket: they are
/// kept in memory only, never logged, persisted, copied into a connection file or
/// included in `description`/`debugDescription`. ``VNCSession`` receives only
/// ``vncPassword``; the ticket is used solely as the `vncticket` query parameter of the
/// `vncwebsocket` request.
///
/// Proxmox returns `port` inside `5900...5999` (the QEMU VNC listener range) and a
/// `ticket` the websocket endpoint authenticates. PVE 8 also returns the QEMU VNC
/// password explicitly; older versions expect the ticket prefix before the first `:`
/// (legacy layout), which ``vncPassword`` falls back to.
public struct ProxmoxVNCProxy: Sendable, Equatable {
    /// QEMU's VNC port (`vncproxy` `port` field), 5900–5999.
    public let port: Int
    /// One-time websocket ticket. **Secret**: never log or persist.
    public let ticket: String
    /// QEMU VNC authentication password, when Proxmox returned one. **Secret**.
    public let password: String?
    /// Node certificate PEM/metadata returned by `vncproxy` (informational).
    public let certificate: String?
    /// User the ticket was issued to (informational; not a secret by itself).
    public let user: String?

    public init(port: Int, ticket: String, password: String? = nil,
                certificate: String? = nil, user: String? = nil) {
        self.port = port
        self.ticket = ticket
        self.password = password
        self.certificate = certificate
        self.user = user
    }

    /// Password to give ``VNCConfiguration`` for VNC Authentication.
    ///
    /// Prefers the explicit `password` field. Without one, legacy Proxmox tickets carry
    /// the password as the prefix before the first `:`; when the ticket has no colon the
    /// whole ticket is used (QEMU pads/truncates to 8 bytes during VNC authentication).
    public var vncPassword: String? {
        if let password, !password.isEmpty { return password }
        guard !ticket.isEmpty else { return nil }
        guard let separator = ticket.firstIndex(of: ":") else { return ticket }
        let prefix = String(ticket[..<separator])
        return prefix.isEmpty ? ticket : prefix
    }
}

// The ticket and password are secrets (see the type documentation). Redacting them from
// the synthesized reflection output keeps a stray `String(describing:)`, a log line or a
// crash report from leaking them; the port and user are not secrets.
extension ProxmoxVNCProxy: CustomStringConvertible, CustomDebugStringConvertible {
    public var description: String {
        "ProxmoxVNCProxy(port: \(port), ticket: <redacted>, password: <redacted>, user: \(user ?? "nil"))"
    }

    public var debugDescription: String { description }
}
