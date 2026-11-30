import Foundation
import SpiceWire
import WebDAV

/// State of the SPICE webdav port channel.
///
/// The channel type (10, `SPICE_CHANNEL_WEBDAV`) is server-authoritative, so the
/// port state machine mirrors `spice-gtk/src/channel-port.c`: `PORT_INIT.opened`
/// and `PORT_EVENT` control whether the guest daemon (`spice-webdavd`) is ready,
/// and receiving data also counts as opened.
public enum WebDAVChannelState: Sendable, Equatable {
    /// The channel is linked but the guest port has not been opened (no
    /// `spice-webdavd` yet, or it stopped). Serving resumes on `PORT_EVENT OPENED`.
    case waitingForGuest
    /// The guest port is open: mux frames are served by the WebDAV engine.
    case ready
    /// The channel stopped. No further input is accepted.
    case closed
}

/// Non-fatal observations from the webdav channel. A channel failure must never
/// end the SPICE session; the session forwards these to the app and stays up.
public enum WebDAVChannelEvent: Sendable, Equatable {
    case state(WebDAVChannelState)
    /// Number of guest HTTP connections (mux client ids) currently served.
    case clientCount(Int)
    /// The channel stopped on its own (protocol error, send failure, transport
    /// EOF). The session keeps running with folder sharing unavailable.
    case error(String)
}

/// The SPICE webdav port channel: transports the guest daemon's HTTP byte
/// streams to an in-process `WebDAVServerCore` (docs/review/05-webdav.md).
///
/// Layering: `SPICEVMC_DATA` (101) payloads are fed to `WebDAVMuxDecoder`, which
/// yields one `(client_id, payload)` frame per guest HTTP connection. Data frames
/// go to `WebDAVServerCore.receive(clientID:bytes:)`; a zero-length frame means
/// the guest closed that HTTP connection (`closeClient`). Engine output is
/// wrapped back into mux frames and sent as `SPICEVMC_DATA`. Sending happens on a
/// separate writer task with a bounded queue, so a stalled guest can only drop
/// its own HTTP clients — never block the receive loop or the SPICE session.
///
/// The channel never holds a security scope: the caller keeps the selected
/// folder's scope for as long as the engine lives (AGENTS.md §9).
public actor WebDAVChannel {
    /// Port name spice-server maps to `SPICE_CHANNEL_WEBDAV`
    /// (`org.spice-space.webdav.0`). A type-10 channel is server-authoritative, so
    /// any name is accepted; this one is recorded for diagnostics.
    public static let standardPortName = "org.spice-space.webdav.0"

    /// Channel capabilities advertised on the link. The MVP does not negotiate
    /// `SPICE_SPICEVMC_CAP_DATA_COMPRESS_LZ4`, so compressed data is a protocol
    /// violation (docs/review/05-webdav.md "Compressed data").
    public static let capabilities = CapabilitySet()

    /// One queued mux payload plus the client it belongs to (for eviction).
    private struct Outbound: Sendable {
        let clientID: Int64
        let payload: [UInt8]
    }

    /// Per-client queued output ceiling. The engine hands over at most
    /// `WebDAVLimit.maxOutputPerCallBytes` (256 KiB) per call; the slack covers
    /// mux framing plus one batch in flight, so a legitimate large `GET` is
    /// paused (drained later by the writer) instead of being evicted.
    static let maxClientQueueBytes = WebDAVLimit.maxOutputPerCallBytes + 128 * 1024
    /// Per-channel queued output ceiling (design: 1 MiB per channel).
    static let maxChannelQueueBytes = 1024 * 1024
    /// Extra room reserved for mux framing and the writer's current frame.
    private static let drainHeadroomBytes = 64 * 1024

    public nonisolated let id: UInt8
    private let connection: ChannelConnection
    private let events: AsyncStream<WebDAVChannelEvent>.Continuation
    private let log = ChannelLogger(category: "webdav")
    /// How often idle/head deadlines are enforced while the guest is silent.
    /// `WebDAVServerCore` only sweeps when it receives bytes, so a connection whose
    /// guest stopped sending would otherwise never time out.
    static let defaultTimeoutSweepInterval: Duration = .seconds(5)
    private let timeoutSweepInterval: Duration
    /// Creates the per-folder engine. Injectable so tests can drive its clock.
    private let serverFactory: @Sendable (URL, SharedFolderPolicy) -> WebDAVServerCore

    private var decoder = WebDAVMuxDecoder()
    private var server: WebDAVServerCore?
    private var currentRoot: URL?
    private var currentPolicy: SharedFolderPolicy?

    private var currentState = WebDAVChannelState.waitingForGuest
    private var portName: String?
    private var standardPortNameObserved = false
    private var activeClients: Set<Int64> = []
    /// Clients whose engine output did not fit the outbound budget yet; the
    /// writer resumes draining them as the queue drains.
    private var needsDrain: Set<Int64> = []
    private var closed = false

    /// Outbound mux payloads in send order. `outboundStart` makes dequeue O(1)
    /// even when a hostile guest churns tiny EOF frames.
    private var outbound: [Outbound] = []
    private var outboundStart = 0
    private var outboundByteCount = 0
    private var outboundBytesByClient: [Int64: Int] = [:]
    private var writerTask: Task<Void, Never>?
    private var writerWaiter: CheckedContinuation<Void, Never>?
    private var timeoutTask: Task<Void, Never>?

    public init(id: UInt8, connection: ChannelConnection,
                events: AsyncStream<WebDAVChannelEvent>.Continuation) {
        self.init(id: id, connection: connection, events: events,
                  timeoutSweepInterval: Self.defaultTimeoutSweepInterval,
                  serverFactory: { WebDAVServerCore(root: $0, policy: $1) })
    }

    /// Internal seam for deterministic timeout tests; the production initializer
    /// above always uses the real clock and the default interval.
    init(id: UInt8, connection: ChannelConnection,
         events: AsyncStream<WebDAVChannelEvent>.Continuation,
         timeoutSweepInterval: Duration,
         serverFactory: @escaping @Sendable (URL, SharedFolderPolicy) -> WebDAVServerCore) {
        self.id = id
        self.connection = connection
        self.events = events
        self.timeoutSweepInterval = timeoutSweepInterval
        self.serverFactory = serverFactory
    }

    // MARK: - Observable state

    /// Current port state (`.closed` once the channel stopped).
    public var state: WebDAVChannelState { currentState }

    /// Port name from `PORT_INIT` (server-supplied; log it `.private` only).
    public var advertisedPortName: String? { portName }

    /// Whether `PORT_INIT` carried the standard `org.spice-space.webdav.0` name.
    public var usesStandardPortName: Bool { standardPortNameObserved }

    /// Guest HTTP connections (mux client ids) currently known to the engine.
    public var connectedClientCount: Int { activeClients.count }

    // MARK: - Lifecycle

    /// Receives until the channel ends. Throws on transport EOF/errors and on
    /// hostile input, so the session's optional-channel wrapper can drop it while
    /// the rest of the session keeps running.
    public func run() async throws {
        ensureWriter()
        ensureTimeoutMonitor()
        do {
            try await receiveLoop()
        } catch {
            await shutDown(reportingError: error is CancellationError ? nil : Self.userMessage(for: error))
            throw error
        }
    }

    /// Stops the channel, its engine and its writer. Idempotent; used by session
    /// teardown and by tests.
    public func close() async {
        await shutDown(reportingError: nil)
    }

    // MARK: - Folder wiring

    /// Creates or reconfigures the engine for `root`. Changing the root closes
    /// every guest HTTP connection first (`size == 0` mux frames) so no response
    /// mixes files from two folders; a policy-only change keeps the connections.
    public func setRoot(_ root: URL, policy: SharedFolderPolicy) async {
        guard !closed else { return }
        if currentRoot == root, let server {
            await server.updatePolicy(policy)
            currentPolicy = policy
            return
        }
        await dropClients(sendEOF: true)
        if let server { await server.shutdown() }
        server = serverFactory(root, policy)
        currentRoot = root
        currentPolicy = policy
        log.info("webdav: shared folder configured (policy write=\(policy.allowsGuestWrite))")
    }

    /// Revokes the shared folder: guest connections are closed and the engine is
    /// shut down. The channel and its port stay alive for a later selection.
    public func clearRoot() async {
        guard !closed else { return }
        await dropClients(sendEOF: true)
        if let server { await server.shutdown() }
        server = nil
        currentRoot = nil
        currentPolicy = nil
        log.info("webdav: shared folder cleared")
    }

    // MARK: - Receive loop

    private func receiveLoop() async throws {
        while true {
            try Task.checkCancellation()
            await connection.messageHandled()
            let message = try await connection.nextMessage()
            switch message.type {
            case PortServerMessage.initialize.rawValue:
                try await handleInit(message.payload)
            case PortServerMessage.event.rawValue:
                try await handleEvent(message.payload)
            case SpiceVMCMessage.data.rawValue:
                try await handleData(message.payload)
            case SpiceVMCMessage.compressedData.rawValue:
                // We never advertised LZ4 for this channel; a compression stream we
                // were not asked to use is a protocol violation. Close this channel
                // only (docs/review/05-webdav.md).
                log.error("webdav: compressed data received without LZ4 negotiation")
                throw ChannelError.malformed("compressed webdav data")
            default:
                log.debug("webdav: ignoring message type \(message.type)")
            }
        }
    }

    private func handleInit(_ payload: [UInt8]) async throws {
        let info: PortInit
        do {
            info = try PortInit(decoding: payload)
        } catch {
            throw ChannelError.malformed("malformed PORT_INIT")
        }
        let name = info.nameString
        portName = name
        standardPortNameObserved = name == Self.standardPortName
        // Server-supplied text: sanitized and `.private`.
        log.sensitive("webdav port name:", ChannelLogger.sanitize(name))
        if info.opened {
            setState(.ready, forced: true)
        } else {
            if currentState == .ready { await dropClientsForPortClose() }
            setState(.waitingForGuest, forced: true)
        }
    }

    private func handleEvent(_ payload: [UInt8]) async throws {
        let event: PortEvent
        do {
            event = try PortEvent(decoding: payload)
        } catch {
            throw ChannelError.malformed("malformed PORT_EVENT")
        }
        switch event.kind {
        case .opened:
            setState(.ready)
        case .closed, .break:
            if currentState == .ready { await dropClientsForPortClose() }
            setState(.waitingForGuest)
        }
    }

    private func handleData(_ bytes: [UInt8]) async throws {
        // Receiving data also implies the port is open (docs/review/05-webdav.md U2,
        // spice-gtk channel-port.c).
        setState(.ready)
        let frames: [WebDAVFrame]
        do {
            frames = try decoder.feed(bytes)
        } catch {
            throw ChannelError.malformed("webdav mux")
        }
        for frame in frames {
            await handle(frame)
        }
    }

    private func handle(_ frame: WebDAVFrame) async {
        let clientID = frame.clientID
        if frame.isEOF {
            // The guest closed this HTTP connection: drop its state and queued output.
            let wasActive = activeClients.remove(clientID) != nil
            needsDrain.remove(clientID)
            discardQueued(clientID: clientID)
            await server?.closeClient(clientID)
            if wasActive { events.yield(.clientCount(activeClients.count)) }
            return
        }
        if activeClients.insert(clientID).inserted {
            events.yield(.clientCount(activeClients.count))
        }
        guard let server else {
            // No folder is shared: close the guest's HTTP connection at once rather
            // than buffering requests the app never asked to serve.
            activeClients.remove(clientID)
            submit(clientID: clientID,
                   payloads: WebDAVMux.encodeFrames(clientID: clientID, data: []))
            events.yield(.clientCount(activeClients.count))
            return
        }
        var outputs = await server.receive(clientID: clientID, bytes: frame.data)
        while true {
            let outcome = await enqueueOutputs(outputs)
            if outcome.finished.contains(clientID) { return }
            if outcome.skipped.contains(clientID) {
                // Outbound budget is full: keep the request paused in the engine and
                // let the writer resume it from `pumpDrains()`.
                needsDrain.insert(clientID)
                return
            }
            guard canDrainMore(clientID) else {
                needsDrain.insert(clientID)
                return
            }
            outputs = await server.drain(clientID: clientID)
            if outputs.isEmpty { return }
        }
    }

    private func dropClientsForPortClose() async {
        let clients = activeClients
        activeClients.removeAll()
        needsDrain.removeAll()
        // The guest daemon stopped: every HTTP connection is gone and queued
        // responses can never be delivered.
        discardAllOutbound()
        if let server {
            for clientID in clients { await server.closeClient(clientID) }
        }
        if !clients.isEmpty { events.yield(.clientCount(0)) }
    }

    /// Closes guest connections and, when the port is still open, tells the guest
    /// with a zero-length mux frame per connection.
    private func dropClients(sendEOF: Bool) async {
        let clients = activeClients
        activeClients.removeAll()
        needsDrain.removeAll()
        for clientID in clients {
            discardQueued(clientID: clientID)
            await server?.closeClient(clientID)
            if sendEOF, !closed {
                submit(clientID: clientID,
                       payloads: WebDAVMux.encodeFrames(clientID: clientID, data: []))
            }
        }
        if !clients.isEmpty { events.yield(.clientCount(0)) }
    }

    private func setState(_ newState: WebDAVChannelState, forced: Bool = false) {
        if currentState == newState {
            if forced { events.yield(.state(newState)) }
            return
        }
        currentState = newState
        events.yield(.state(newState))
    }

    // MARK: - Output path (bounded queue + writer task)

    private struct EnqueueOutcome {
        var skipped: Set<Int64> = []
        var finished: Set<Int64> = []
    }

    private func enqueueOutputs(_ outputs: [WebDAVOutput]) async -> EnqueueOutcome {
        var outcome = EnqueueOutcome()
        for output in outputs {
            switch output {
            case .end(let clientID):
                if activeClients.remove(clientID) != nil {
                    events.yield(.clientCount(activeClients.count))
                }
                needsDrain.remove(clientID)
                submit(clientID: clientID,
                       payloads: WebDAVMux.encodeFrames(clientID: clientID, data: []))
                outcome.finished.insert(clientID)
            case .bytes(let clientID, let data):
                // A batch can carry several outputs for the same client (a sweep may
                // also include other clients). Never queue more for a client this call
                // already dropped.
                guard !outcome.skipped.contains(clientID) else { continue }
                let payloads = WebDAVMux.encodeFrames(clientID: clientID, data: [UInt8](data))
                let bytes = payloads.reduce(0) { $0 + $1.count }
                let projectedClient = outboundBytesByClient[clientID, default: 0] + bytes
                let projectedTotal = outboundByteCount + bytes
                guard projectedClient <= Self.maxClientQueueBytes,
                      projectedTotal <= Self.maxChannelQueueBytes
                else {
                    // The guest is not draining fast enough: drop its HTTP connections
                    // instead of pinning memory. Only this channel is affected.
                    await evict(clientID)
                    outcome.skipped.insert(clientID)
                    outcome.finished.insert(clientID)
                    continue
                }
                append(payloads, clientID: clientID)
            }
        }
        return outcome
    }

    /// Whether another engine batch for `clientID` fits the outbound budget.
    private func canDrainMore(_ clientID: Int64) -> Bool {
        let projectedClient = outboundBytesByClient[clientID, default: 0]
            + WebDAVLimit.maxOutputPerCallBytes + Self.drainHeadroomBytes
        let projectedTotal = outboundByteCount
            + WebDAVLimit.maxOutputPerCallBytes + Self.drainHeadroomBytes
        return projectedClient <= Self.maxClientQueueBytes && projectedTotal <= Self.maxChannelQueueBytes
    }

    /// Resumes draining clients whose output was paused by back-pressure. Called
    /// by the writer as queued bytes leave the channel.
    private func pumpDrains() async {
        guard !closed, !needsDrain.isEmpty else { return }
        for clientID in Array(needsDrain) {
            guard !closed else { return }
            guard activeClients.contains(clientID), let server else {
                needsDrain.remove(clientID)
                continue
            }
            while true {
                guard canDrainMore(clientID) else { return }
                let outputs = await server.drain(clientID: clientID)
                if outputs.isEmpty {
                    needsDrain.remove(clientID)
                    break
                }
                let outcome = await enqueueOutputs(outputs)
                if outcome.finished.contains(clientID) {
                    needsDrain.remove(clientID)
                    break
                }
                if outcome.skipped.contains(clientID) { break }
            }
        }
    }

    private func append(_ payloads: [[UInt8]], clientID: Int64) {
        for payload in payloads {
            outbound.append(Outbound(clientID: clientID, payload: payload))
            outboundByteCount += payload.count
            outboundBytesByClient[clientID, default: 0] += payload.count
        }
        ensureWriter()
        resumeWriter()
    }

    /// Queues frames unless the channel budget is already exhausted. EOF frames
    /// are tiny; dropping one only affects a guest connection that is already
    /// being dropped, so the queue stays hard-bounded.
    private func submit(clientID: Int64, payloads: [[UInt8]]) {
        guard !closed else { return }
        let bytes = payloads.reduce(0) { $0 + $1.count }
        guard outboundByteCount + bytes <= Self.maxChannelQueueBytes else {
            log.debug("webdav: output queue full; dropping \(bytes) bytes for a guest client")
            return
        }
        append(payloads, clientID: clientID)
    }

    private func ensureWriter() {
        guard writerTask == nil else { return }
        writerTask = Task { [weak self] in
            guard let self else { return }
            await self.writeLoop()
        }
    }

    /// Enforces the engine's idle/head deadlines even while no guest bytes arrive.
    /// The engine sweeps on `receive` as well, but a guest that opens connections and
    /// then goes silent would never trigger that path.
    private func ensureTimeoutMonitor() {
        guard timeoutTask == nil, !closed else { return }
        let interval = timeoutSweepInterval
        timeoutTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self else { return }
                await self.enforceTimeouts()
            }
        }
    }

    private func enforceTimeouts() async {
        guard !closed, let server else { return }
        let outputs = await server.sweepTimeouts()
        guard !closed, !outputs.isEmpty else { return }
        _ = await enqueueOutputs(outputs)
    }


    private func writeLoop() async {
        while true {
            if closed {
                discardAllOutbound()
                return
            }
            guard outboundStart < outbound.count else {
                await waitForWork()
                continue
            }
            let item = outbound[outboundStart]
            outboundStart += 1
            if outboundStart == outbound.count {
                outbound.removeAll(keepingCapacity: true)
                outboundStart = 0
            } else if outboundStart > 1024 {
                outbound.removeFirst(outboundStart)
                outboundStart = 0
            }
            outboundByteCount -= item.payload.count
            if let remaining = outboundBytesByClient[item.clientID] {
                if remaining > item.payload.count {
                    outboundBytesByClient[item.clientID] = remaining - item.payload.count
                } else {
                    outboundBytesByClient.removeValue(forKey: item.clientID)
                }
            }
            do {
                let message = SpiceMessage(type: SpiceVMCMessage.data.rawValue, payload: item.payload)
                try await connection.send(message)
            } catch {
                await sendFailed(error)
                return
            }
            if !needsDrain.isEmpty { await pumpDrains() }
        }
    }

    private func waitForWork() async {
        guard outboundStart >= outbound.count, !closed else { return }
        await withCheckedContinuation { continuation in
            if outboundStart >= outbound.count, !closed {
                writerWaiter = continuation
            } else {
                continuation.resume()
            }
        }
    }

    private func resumeWriter() {
        guard let waiter = writerWaiter else { return }
        writerWaiter = nil
        waiter.resume()
    }

    private func sendFailed(_ error: any Error) async {
        guard !closed else { return }
        log.sensitive("webdav send failed:", ChannelLogger.sanitize("\(error)"))
        await shutDown(reportingError: "Sending folder data to the guest failed.")
    }

    private func evict(_ clientID: Int64) async {
        let wasActive = activeClients.remove(clientID) != nil
        needsDrain.remove(clientID)
        discardQueued(clientID: clientID)
        await server?.closeClient(clientID)
        submit(clientID: clientID,
               payloads: WebDAVMux.encodeFrames(clientID: clientID, data: []))
        if wasActive { events.yield(.clientCount(activeClients.count)) }
        log.debug("webdav: dropped guest client (output backpressure)")
    }

    private func discardQueued(clientID: Int64) {
        guard outboundStart < outbound.count else {
            outboundBytesByClient.removeValue(forKey: clientID)
            return
        }
        var kept: [Outbound] = []
        kept.reserveCapacity(outbound.count - outboundStart)
        var removed = 0
        for index in outboundStart..<outbound.count {
            let item = outbound[index]
            if item.clientID == clientID {
                removed += item.payload.count
            } else {
                kept.append(item)
            }
        }
        outbound = kept
        outboundStart = 0
        outboundByteCount = max(0, outboundByteCount - removed)
        outboundBytesByClient.removeValue(forKey: clientID)
    }

    private func discardAllOutbound() {
        outbound.removeAll()
        outboundStart = 0
        outboundByteCount = 0
        outboundBytesByClient.removeAll()
        resumeWriter()
    }

    // MARK: - Teardown

    private func shutDown(reportingError message: String?) async {
        if !closed {
            closed = true
            if let message { events.yield(.error(message)) }
            if currentState != .closed {
                currentState = .closed
                events.yield(.state(.closed))
            }
        }
        discardAllOutbound()
        needsDrain.removeAll()
        writerTask?.cancel()
        writerTask = nil
        timeoutTask?.cancel()
        timeoutTask = nil
        activeClients.removeAll()
        decoder.reset()
        if let server { await server.shutdown() }
        server = nil
        currentRoot = nil
        currentPolicy = nil
        await connection.close()
        events.finish()
    }

    private static func userMessage(for error: any Error) -> String {
        guard let channelError = error as? ChannelError else {
            return "Folder sharing stopped unexpectedly."
        }
        switch channelError {
        case .malformed(let reason) where reason.contains("compressed"):
            return "Folder sharing stopped: unsupported compressed data."
        default:
            return "Folder sharing stopped: invalid data from the guest."
        }
    }
}
