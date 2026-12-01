import Foundation

/// Errors raised by the native RFB/VNC client core.
///
/// All server-supplied text is already bounded by the parser before it reaches an
/// error; `errorDescription` is safe to show in a connection sheet. The exception is
/// `serverRefused`, whose reason string comes from the server (bounded to
/// `VNCLimits.maxReasonBytes`).
public enum VNCError: Error, Equatable, Sendable, LocalizedError {
    /// A `VNCConfiguration` value is outside the supported range.
    case invalidConfiguration(String)
    /// The 12-byte `ProtocolVersion` message was not `RFB xxx.yyy\n`.
    case invalidProtocolVersion(String)
    /// The server's version cannot be negotiated (older than 3.3 or not RFB).
    case unsupportedProtocolVersion(String)
    /// The server refused the connection and supplied a reason string.
    case serverRefused(reason: String)
    /// The server offered no security type this client implements.
    case unsupportedSecurityTypes([UInt8])
    /// The server requires VNC Authentication but no password was configured.
    case authenticationRequired
    /// VNC Authentication was selected but the configured password is empty.
    case emptyPassword
    /// The server rejected the VNC Authentication response (optionally with a reason).
    case authenticationFailed(reason: String?)
    /// The server sent data that violates RFB or exceeds a safety limit.
    case protocolError(String)
    /// `ServerInit` announced a framebuffer larger than the configured limits.
    case framebufferTooLarge(width: Int, height: Int)
    /// The server used an encoding this client did not request and cannot skip.
    case unsupportedEncoding(Int32)
    /// `ServerInit` carried a pixel format the client cannot interpret.
    case invalidPixelFormat
    /// Clipboard text exceeds the configured size limit.
    case clipboardTooLarge(bytes: Int)
    /// The byte stream ended (server closed the connection or the peer disconnected).
    case connectionClosed
    /// Writing to the byte stream failed.
    case writeFailed
    /// The operation was cancelled.
    case cancelled
    /// `start()` was called more than once.
    case alreadyStarted
    /// The session was not started before an operation that needs the connection.
    case notStarted
    /// The session was closed.
    case sessionClosed
    /// VNC Authentication is unavailable because CommonCrypto is not available.
    case cryptoUnavailable
    /// CommonCrypto failed to process the DES challenge.
    case cryptoFailure
    /// zlib compression or decompression failed, or exceeded the configured bound.
    case compressionFailure(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidConfiguration(detail):
            return "Invalid VNC configuration: \(detail)"
        case let .invalidProtocolVersion(raw):
            return "The server did not send a valid RFB protocol version (\(raw))."
        case let .unsupportedProtocolVersion(raw):
            return "Unsupported RFB protocol version \(raw); this client supports RFB 3.3, 3.7 and 3.8."
        case let .serverRefused(reason):
            return "The VNC server refused the connection: \(reason)"
        case let .unsupportedSecurityTypes(types):
            let list = types.map(String.init).joined(separator: ", ")
            return "The VNC server offered no supported security type (offered: \(list)); only None and VNC Authentication are implemented."
        case .authenticationRequired:
            return "The VNC server requires a password for VNC Authentication."
        case .emptyPassword:
            return "VNC Authentication requires a non-empty password."
        case let .authenticationFailed(reason):
            if let reason, !reason.isEmpty {
                return "VNC authentication failed: \(reason)"
            }
            return "VNC authentication failed (wrong password or the server closed the connection)."
        case let .protocolError(detail):
            return "VNC protocol error: \(detail)"
        case let .framebufferTooLarge(width, height):
            return "The remote framebuffer is too large (\(width)×\(height) pixels)."
        case let .unsupportedEncoding(encoding):
            return "The VNC server used unsupported encoding \(encoding)."
        case .invalidPixelFormat:
            return "The VNC server sent an unusable pixel format."
        case let .clipboardTooLarge(bytes):
            return "Clipboard text is too large (\(bytes) bytes)."
        case .connectionClosed:
            return "The VNC server closed the connection."
        case .writeFailed:
            return "Failed to send data to the VNC server."
        case .cancelled:
            return "The VNC operation was cancelled."
        case .alreadyStarted:
            return "The VNC session was already started."
        case .notStarted:
            return "The VNC session has not finished connecting."
        case .sessionClosed:
            return "The VNC session is closed."
        case .cryptoUnavailable:
            return "VNC Authentication is not available on this platform."
        case .cryptoFailure:
            return "VNC Authentication failed while encrypting the challenge."
        case let .compressionFailure(detail):
            return "Clipboard compression error: \(detail)"
        }
    }

    /// Maps an arbitrary stream/transport error to a typed VNC error.
    static func map(_ error: any Error) -> VNCError {
        if let vnc = error as? VNCError {
            return vnc
        }
        if let stream = error as? VNCStreamError {
            switch stream {
            case .endOfStream, .closed:
                return .connectionClosed
            case .cancelled:
                return .cancelled
            case let .invalidCount(count):
                return .protocolError("invalid stream read count \(count)")
            }
        }
        if error is CancellationError {
            return .cancelled
        }
        return .connectionClosed
    }
}

/// Errors thrown by `VNCByteStream` implementations.
public enum VNCStreamError: Error, Equatable, Sendable {
    /// The peer closed the stream before the requested bytes arrived.
    case endOfStream
    /// `close()` was called locally.
    case closed
    /// The reading task was cancelled while waiting for bytes.
    case cancelled
    /// A caller requested a negative number of bytes.
    case invalidCount(Int)
}
