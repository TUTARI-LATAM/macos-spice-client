import Foundation

/// One chunk of output for the SPICE webdav channel.
///
/// `.bytes` is at most 64 KiB and belongs to `clientID`; `.end` means the guest
/// connection was closed and the channel should send a zero-length mux frame
/// (EOF) for that client. The channel wraps `.bytes` in webdav mux frames
/// (`WebDAVMux.encodeFrames`), splitting the rare 64 KiB chunk that does not fit
/// into one uint16-sized frame.
public enum WebDAVOutput: Sendable, Equatable {
    case bytes(clientID: Int64, data: Data)
    case end(clientID: Int64)
}

/// In-process HTTP/1.1 + WebDAV server over a user-selected folder.
///
/// There is no listening socket: the SPICE webdav port channel feeds each guest
/// HTTP connection's bytes in (`receive(clientID:bytes:)`) and sends the returned
/// chunks back over `SPICEVMC_DATA` / the inner mux. One actor owns every
/// connection state and the `SharedDirectory`, so request handling is serialized
/// and filesystem mutations cannot interleave.
///
/// Streaming contract: `receive`/`drain` return at most 256 KiB per call. A large
/// GET continues over subsequent `drain(clientID:)` calls until `[]` is
/// returned; the channel should drain after writing the previous batch.
///
/// Capability scope: DAV class 1. `LOCK`/`UNLOCK`/`PROPPATCH` answer 405, so
/// Windows `WebClient` writes that require class-2 locks are not claimed; Linux
/// `gvfs`/`davfs2` read/write does not need locks. The SPICE channel is the trust
/// boundary: no HTTP authentication is performed.
public actor WebDAVServerCore {
    private struct Client {
        let processor: WebDAVRequestProcessor
        let connection: HTTPConnection
        var lastActivity: Date
    }

    private let directory: SharedDirectory?
    private let rootError: SharedDirectoryError?
    private let session: WebDAVSessionState
    private let clock: @Sendable () -> Date
    private var clients: [Int64: Client] = [:]
    private var isShutdown = false

    /// Creates the engine for `root`.
    ///
    /// A root that cannot be opened does not throw: the engine stays alive and
    /// answers every request with `503 Service Unavailable` (the channel/app
    /// reports the folder as unavailable instead of failing the session).
    /// The folder's security scope must be held by the caller for the lifetime of
    /// this object.
    public init(root: URL, policy: SharedFolderPolicy) {
        self.init(root: root, policy: policy, clock: { Date() })
    }

    /// Clock-injecting initializer (internal: deterministic timeout tests).
    init(root: URL, policy: SharedFolderPolicy, clock: @escaping @Sendable () -> Date) {
        self.clock = clock
        session = WebDAVSessionState(policy: policy)
        var openedDirectory: SharedDirectory?
        var failure: SharedDirectoryError?
        do {
            openedDirectory = try SharedDirectory(root: root)
        } catch let error as SharedDirectoryError {
            failure = error
        } catch {
            failure = .invalidRoot
        }
        directory = openedDirectory
        rootError = failure
    }

    /// Replaces the sharing policy. New requests use it immediately; a request
    /// body already in flight is still checked per chunk (a revoked write is
    /// aborted with 403).
    public func updatePolicy(_ policy: SharedFolderPolicy) async {
        session.policy = policy
    }

    /// Feeds one `SPICEVMC_DATA` payload for `clientID` and returns everything
    /// produced so far. Call `drain(clientID:)` afterwards if a large response
    /// needs more output than this call's budget.
    public func receive(clientID: Int64, bytes: [UInt8]) async -> [WebDAVOutput] {
        guard !isShutdown else { return [.end(clientID: clientID)] }
        let now = clock()
        var outputs = sweepLocked(now: now)

        guard bytes.count <= WebDAVLimit.maxIncomingMessageBytes else {
            // One SPICE message per mux frame: anything larger violates the
            // channel contract. Drop the guest connection, keep the engine alive.
            if let client = clients.removeValue(forKey: clientID) {
                client.connection.close()
                outputs.append(.end(clientID: clientID))
            } else {
                outputs.append(.end(clientID: clientID))
            }
            return outputs
        }

        if clients[clientID] == nil {
            guard clients.count < WebDAVLimit.maxClients else {
                outputs.append(.end(clientID: clientID))
                return outputs
            }
            let processor = WebDAVRequestProcessor(
                directory: directory,
                session: session,
                rootError: rootError
            )
            let connection = HTTPConnection(
                clientID: clientID,
                limits: HTTPLimits.default,
                delegate: processor
            )
            clients[clientID] = Client(processor: processor, connection: connection, lastActivity: now)
        }

        guard var client = clients[clientID] else { return outputs }
        client.lastActivity = now
        clients[clientID] = client
        client.connection.receive(bytes, now: now)
        outputs += collectOutputLocked(clientID: clientID)
        return outputs
    }

    /// Returns the next output batch for a client whose response was only partly
    /// handed out by `receive`. Returns `[]` when there is nothing pending.
    public func drain(clientID: Int64) async -> [WebDAVOutput] {
        guard !isShutdown else { return [] }
        return collectOutputLocked(clientID: clientID)
    }

    /// Closes one guest connection (the guest's HTTP connection went away or the
    /// webdav channel is being torn down). No output is produced; the channel
    /// already knows the client is gone.
    public func closeClient(_ clientID: Int64) async {
        guard let client = clients.removeValue(forKey: clientID) else { return }
        client.connection.close()
    }

    /// Closes every guest connection and stops accepting input. The channel should
    /// emit zero-length mux frames for its client table afterwards.
    public func shutdown() async {
        isShutdown = true
        for client in clients.values {
            client.connection.close()
        }
        clients.removeAll()
    }

    /// Enforces idle/request-head deadlines for clients that are otherwise silent.
    /// Returns `.end`/error responses for the connections it closed. The channel
    /// may call this periodically; `receive` also sweeps.
    public func sweepTimeouts() async -> [WebDAVOutput] {
        guard !isShutdown else { return [] }
        return sweepLocked(now: clock())
    }

    // MARK: - Actor-isolated plumbing

    private func sweepLocked(now: Date) -> [WebDAVOutput] {
        var outputs: [WebDAVOutput] = []
        for clientID in Array(clients.keys) {
            guard let client = clients[clientID] else { continue }
            if let started = client.connection.headDeadlineStart,
               now.timeIntervalSince(started) > WebDAVLimit.requestHeadTimeout
            {
                client.connection.enqueueTimeoutResponse()
                outputs += collectOutputLocked(clientID: clientID)
            } else if client.connection.isIdle,
                      now.timeIntervalSince(client.lastActivity) > WebDAVLimit.idleTimeout
            {
                clients.removeValue(forKey: clientID)
                client.connection.close()
                outputs.append(.end(clientID: clientID))
            } else if client.connection.hasRequestInFlight,
                      let lastProgress = client.connection.lastProgressAt,
                      now.timeIntervalSince(lastProgress) > WebDAVLimit.idleTimeout
            {
                // No bytes in and none out for a whole idle period: a stalled body
                // (PUT) or a guest that stopped reading (large GET). Close it so the
                // engine releases the client, file stream and any PUT temp file.
                client.connection.enqueueTimeoutResponse()
                outputs += collectOutputLocked(clientID: clientID)
            }
        }
        return outputs
    }

    private func collectOutputLocked(clientID: Int64) -> [WebDAVOutput] {
        guard let client = clients[clientID] else { return [] }
        var outputs: [WebDAVOutput] = []
        var produced = 0
        while produced < WebDAVLimit.maxOutputPerCallBytes {
            let remaining = WebDAVLimit.maxOutputPerCallBytes - produced
            let chunks = client.connection.drainOutput(totalByteLimit: remaining, now: clock())
            if chunks.isEmpty { break }
            for chunk in chunks {
                outputs.append(.bytes(clientID: clientID, data: Data(chunk)))
                produced += chunk.count
            }
        }
        if client.connection.isFinished {
            clients.removeValue(forKey: clientID)
            outputs.append(.end(clientID: clientID))
        }
        return outputs
    }
}
