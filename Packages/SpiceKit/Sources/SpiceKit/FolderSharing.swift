import Foundation
import SpiceChannels
import WebDAV

/// Whether folder sharing over the SPICE webdav channel is usable for a session.
///
/// Folder sharing is an optional feature: it is never fatal to the session
/// (AGENTS.md §7d / docs/review/05-webdav.md). `unavailable` covers both "the
/// server did not offer a webdav channel" and "the channel could not be used".
public enum FolderSharingState: Sendable, Equatable {
    /// No usable webdav channel: the VM does not have Spice Folder Sharing
    /// enabled (Proxmox: `spice_enhancements foldersharing=1`), the channel could
    /// not be linked, or it ended. The session itself stays connected.
    case unavailable
    /// A webdav channel is linked, but the guest's `spice-webdavd` has not
    /// opened the port yet. Nothing is served.
    case waitingForGuest
    /// The guest daemon opened the port. If a folder is selected, the guest can
    /// read it (and write it when the policy allows).
    case ready
    /// The session ended and folder-sharing events are finished.
    case closed
}

/// One observation about folder sharing for the current session.
///
/// Consume `SpiceSession.folderSharingEvents` on the main actor. Events are
/// separate from `SessionEvent` so existing consumers are unaffected.
public enum FolderSharingEvent: Sendable, Equatable {
    /// `true` when a webdav channel is linked and usable; `false` when it is not
    /// offered, could not be linked, or stopped (the session keeps running).
    case availability(Bool)
    case state(FolderSharingState)
    /// Number of guest HTTP connections the WebDAV engine is currently serving.
    case clientCount(Int)
    /// The folder-sharing channel stopped on its own. Bounded, user-presentable
    /// text; it never ends the SPICE session.
    case error(String)
}

/// A folder chosen for sharing plus the write policy. The app owns the
/// security-scoped access; the session only serves through it.
struct SharedFolderConfiguration: Sendable, Equatable {
    var root: URL
    var policy: SharedFolderPolicy
}

/// Session-scoped folder-sharing bookkeeping.
///
/// Kept in one value so the `SpiceSession` actor's public API can live in this
/// file while the channel wiring stays in `SpiceSession.swift`.
struct FolderSharingSessionState: Sendable {
    var availability = false
    var state: FolderSharingState = .unavailable
    var channel: WebDAVChannel?
    /// Applied as soon as the webdav channel is linked (calls made before the
    /// channel list arrives return `false` but are not lost).
    var pending: SharedFolderConfiguration?
}

extension SpiceSession {
    /// Whether the server offered a webdav channel that this session linked.
    ///
    /// This is session-scoped: a server that does not list the channel, or whose
    /// channel failed to link, reports `false` and folder sharing must stay hidden.
    public func folderSharingAvailability() -> Bool {
        folderSharing.availability
    }

    /// Current folder-sharing state. See `FolderSharingState`.
    public func folderSharingState() -> FolderSharingState {
        folderSharing.state
    }

    /// Serves `root` to the guest over the webdav channel.
    ///
    /// - Parameters:
    ///   - root: a directory the app has already opened with its security-scoped
    ///     access; it must stay accessible until `clearSharedFolder()` or session
    ///     end. The caller owns and releases the scope (never this type).
    ///   - policy: read-only (default) or guest-write policy.
    /// - Returns: `true` when the folder was applied to a live channel. `false`
    ///   when no webdav channel is available yet (the folder is remembered and
    ///   applied if the channel links) or when the channel already closed. A root
    ///   the engine cannot open is served as `503 Service Unavailable` to the
    ///   guest rather than failing the session, so callers should validate the
    ///   folder first.
    @discardableResult
    public func setSharedFolder(_ root: URL, policy: SharedFolderPolicy = .readOnly) async -> Bool {
        guard let channel = folderSharing.channel else {
            folderSharing.pending = SharedFolderConfiguration(root: root, policy: policy)
            return false
        }
        folderSharing.pending = nil
        await channel.setRoot(root, policy: policy)
        return true
    }

    /// Stops serving the shared folder. Guest HTTP connections are closed and the
    /// engine releases the folder; the app then releases its security scope.
    public func clearSharedFolder() async {
        folderSharing.pending = nil
        await folderSharing.channel?.clearRoot()
    }
}
