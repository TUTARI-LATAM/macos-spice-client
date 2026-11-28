import Synchronization

/// Session-wide cap on message payload bytes held by channel read loops.
///
/// Every channel already bounds one message by its own per-type limit
/// (`ChannelConnection.maxMessageSize(for:)`), but a server can open ~26 channels and run
/// their read loops concurrently, so the sum of those limits is >600 MiB (and the old
/// uniform 128 MiB limit multiplied out to >3 GiB). This budget is acquired *before* the
/// payload is read and released when the message's handler has finished, so the aggregate
/// of all buffered payloads stays bounded regardless of how many channels a hostile server
/// opens (SEC-02).
///
/// Draining is fail-fast rather than blocking: the capacity is far above any legal
/// aggregate (the largest real image message is a few MiB), so a message that does not fit
/// means the server is misbehaving and the channel (or session) is ended instead of being
/// queued behind a peer's barrier, which could deadlock (a handler waiting on
/// `WAIT_FOR_CHANNELS` while its peer waits for budget).
public final class ChannelMemoryBudget: Sendable {
    /// Largest aggregate of in-flight channel payloads. Two maximal display messages fit,
    /// which is well above real traffic while keeping the worst case under a quarter GiB.
    public static let defaultCapacity = 256 * 1024 * 1024

    public let capacity: Int
    private let state = Mutex(State())

    private struct State {
        var used = 0
        var peak = 0
    }

    public init(capacity: Int = ChannelMemoryBudget.defaultCapacity) {
        self.capacity = max(0, capacity)
    }

    /// Reserves `bytes` if they fit, returning `false` (reserving nothing) when they do not.
    public func tryAcquire(_ bytes: Int) -> Bool {
        guard bytes > 0 else { return true }
        return state.withLock { state in
            guard bytes <= capacity - state.used else { return false }
            state.used += bytes
            state.peak = max(state.peak, state.used)
            return true
        }
    }

    /// Returns bytes previously reserved by `tryAcquire(_:)`.
    public func release(_ bytes: Int) {
        guard bytes > 0 else { return }
        state.withLock { state in
            // Releasing more than was acquired would break the bound for later messages.
            state.used = max(0, state.used - bytes)
        }
    }

    /// Bytes currently reserved (tests and diagnostics).
    public var currentUsage: Int { state.withLock { $0.used } }

    /// High-water mark since creation (tests and diagnostics).
    public var peakUsage: Int { state.withLock { $0.peak } }
}
