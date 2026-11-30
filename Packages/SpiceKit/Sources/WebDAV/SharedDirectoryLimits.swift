import Foundation

/// Central limits for the WebDAV engine. All are hard bounds derived from
/// docs/review/05-webdav.md; any change needs a regression test.
public enum WebDAVLimit {
    /// Concurrent guest HTTP connections (one per mux client id).
    public static let maxClients = 8
    /// Decoded path length in UTF-8 bytes, including separators.
    public static let maxPathBytes = 1024
    /// One decoded path component.
    public static let maxNameBytes = 255
    /// Maximum path depth (number of components).
    public static let maxDepth = 32
    /// Guest-created entries per session (PUT/MKCOL/COPY/MOVE targets).
    public static let maxEntries = 2000
    /// Absolute per-file write cap (a PUT body larger than this is refused).
    public static let maxFileWriteBytes = 512 * 1024 * 1024
    /// Cumulative guest write bytes per session (PUT + COPY).
    public static let maxSessionWriteBytes = 4 * 1024 * 1024 * 1024
    /// Free space that must remain on the volume before/while accepting writes.
    public static let freeSpaceReserveBytes: Int64 = 256 * 1024 * 1024
    /// PROPFIND Depth:1 entries returned per request.
    public static let maxPropfindEntries = 5000
    /// Absolute HTTP request body cap (also enforced by the HTTP layer).
    public static let maxRequestBodyBytes = 1024 * 1024 * 1024
    /// Maximum bytes in one engine output chunk (fits a mux frame after split).
    public static let maxOutputChunkBytes = 64 * 1024
    /// Bytes handed to the channel by one `receive`/`drain` call (back-pressure).
    public static let maxOutputPerCallBytes = 256 * 1024
    /// Idle keep-alive connection timeout.
    public static let idleTimeout: TimeInterval = 120
    /// Deadline for completing a request head once its first byte arrived.
    public static let requestHeadTimeout: TimeInterval = 30
    /// Maximum accepted `SPICEVMC_DATA` payload for the webdav channel.
    public static let maxIncomingMessageBytes = 128 * 1024
    /// Bodies of methods whose request body we ignore (PROPFIND, DELETE, ...).
    public static let maxIgnoredBodyBytes = 1024 * 1024
}

/// Per-session sharing policy. Read-only unless the user explicitly opts in to
/// guest writes; overwriting existing files is a second, separate opt-in.
public struct SharedFolderPolicy: Sendable, Equatable {
    /// Allow PUT/MKCOL/MOVE/COPY/DELETE from the guest.
    public var allowsGuestWrite: Bool
    /// Allow replacing an existing file/directory (PUT overwrite, MOVE/COPY
    /// `Overwrite: T` onto an existing resource). Only meaningful with writes.
    public var allowsOverwrite: Bool
    /// Guest-created entry budget for this session.
    public var maxEntries: Int
    /// Maximum path depth shared with the guest.
    public var maxDepth: Int
    /// Maximum size of one PUT/COPY target.
    public var maxFileWriteBytes: Int
    /// Cumulative guest write budget for this session.
    public var maxSessionWriteBytes: Int
    /// Free-space floor on the shared volume.
    public var freeSpaceReserveBytes: Int64

    public init(
        allowsGuestWrite: Bool = false,
        allowsOverwrite: Bool = false,
        maxEntries: Int = WebDAVLimit.maxEntries,
        maxDepth: Int = WebDAVLimit.maxDepth,
        maxFileWriteBytes: Int = WebDAVLimit.maxFileWriteBytes,
        maxSessionWriteBytes: Int = WebDAVLimit.maxSessionWriteBytes,
        freeSpaceReserveBytes: Int64 = WebDAVLimit.freeSpaceReserveBytes
    ) {
        self.allowsGuestWrite = allowsGuestWrite
        self.allowsOverwrite = allowsOverwrite
        self.maxEntries = maxEntries
        self.maxDepth = maxDepth
        self.maxFileWriteBytes = maxFileWriteBytes
        self.maxSessionWriteBytes = maxSessionWriteBytes
        self.freeSpaceReserveBytes = freeSpaceReserveBytes
    }

    /// The default: the guest can browse and read the folder only.
    public static let readOnly = SharedFolderPolicy()

    /// Read/write with the default quotas, no overwrite of existing files.
    public static let readWrite = SharedFolderPolicy(allowsGuestWrite: true)
}
