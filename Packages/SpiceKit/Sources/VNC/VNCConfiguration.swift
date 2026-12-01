import Foundation

/// Configuration for one RFB/VNC connection.
///
/// The password (if any) is kept in memory only: it is never logged, persisted or
/// included in `description` output. It is used for VNC Authentication (security
/// type 2) and is truncated/padded to 8 bytes per the RFB specification.
public struct VNCConfiguration: Sendable {
    /// VNC Authentication password. `nil` means the client only accepts security
    /// type None; an empty/all-zero password is rejected when type 2 is selected.
    public var password: String?
    /// `ClientInit` shared flag. `true` (default) keeps other viewers connected.
    public var shared: Bool
    /// Enables the clipboard (both directions). Disabled sessions ignore cut-text
    /// messages and reject `setClipboardText`.
    public var clipboardEnabled: Bool
    /// Maximum clipboard text accepted or sent, in UTF-8 bytes (1 MiB default).
    public var maxClipboardTextBytes: Int
    /// Maximum framebuffer width/height accepted from `ServerInit` (16384 default).
    public var maxFramebufferDimension: Int
    /// Maximum framebuffer allocation in bytes (256 MiB default).
    public var maxFramebufferBytes: Int
    /// Bounded event queue capacity; the reader suspends when the consumer is slow.
    public var eventBufferCapacity: Int

    public init(
        password: String? = nil,
        shared: Bool = true,
        clipboardEnabled: Bool = true,
        maxClipboardTextBytes: Int = VNCConfiguration.defaultMaxClipboardTextBytes,
        maxFramebufferDimension: Int = VNCConfiguration.defaultMaxFramebufferDimension,
        maxFramebufferBytes: Int = VNCConfiguration.defaultMaxFramebufferBytes,
        eventBufferCapacity: Int = 64
    ) {
        self.password = password
        self.shared = shared
        self.clipboardEnabled = clipboardEnabled
        self.maxClipboardTextBytes = maxClipboardTextBytes
        self.maxFramebufferDimension = maxFramebufferDimension
        self.maxFramebufferBytes = maxFramebufferBytes
        self.eventBufferCapacity = eventBufferCapacity
    }

    /// 1 MiB.
    public static let defaultMaxClipboardTextBytes = VNCLimits.defaultMaxClipboardTextBytes
    /// 16384 pixels.
    public static let defaultMaxFramebufferDimension = VNCLimits.defaultMaxFramebufferDimension
    /// 256 MiB.
    public static let defaultMaxFramebufferBytes = VNCLimits.defaultMaxFramebufferBytes

    /// Checks the configuration before any bytes are sent.
    func validate() throws {
        guard maxFramebufferDimension > 0, maxFramebufferDimension <= VNCLimits.defaultMaxFramebufferDimension else {
            throw VNCError.invalidConfiguration(
                "maxFramebufferDimension must be 1...\(VNCLimits.defaultMaxFramebufferDimension)"
            )
        }
        guard maxFramebufferBytes > 0, maxFramebufferBytes <= 4 * 1024 * 1024 * 1024 else {
            throw VNCError.invalidConfiguration("maxFramebufferBytes must be positive")
        }
        guard maxClipboardTextBytes > 0, maxClipboardTextBytes <= VNCLimits.maxClipboardInflatedBytes else {
            throw VNCError.invalidConfiguration(
                "maxClipboardTextBytes must be 1...\(VNCLimits.maxClipboardInflatedBytes)"
            )
        }
        guard eventBufferCapacity > 0, eventBufferCapacity <= 4096 else {
            throw VNCError.invalidConfiguration("eventBufferCapacity must be 1...4096")
        }
    }
}
