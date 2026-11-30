// Port channel messages (spice.proto `channel PortChannel`), used by the
// SPICE webdav channel (`channel WebDAVChannel : PortChannel { }`).
//
// Server→client: `SPICE_MSG_PORT_INIT = 201`, `SPICE_MSG_PORT_EVENT = 202`.
// Client→server: `SPICE_MSGC_PORT_EVENT = 201`.
//
// `PORT_INIT` payload (all little-endian):
//
//     uint32 name_size
//     uint8  name[name_size]   // NUL-terminated, @zero_terminated @marshall
//     uint8  opened
//
// Uncertainty U1 in docs/review/05-webdav.md: whether `name_size` counts the
// trailing NUL. spice.proto marks the array `@zero_terminated @marshall`, and
// spice-gtk's `port_handle_init` treats `name` as a C string; the NUL is part of
// the marshalled buffer in spice-common's generated code, so the counted forms
// are ambiguous. This decoder accepts *both* readings and requires a NUL in
// either case (see `PortInit(decoding:)`). `name` preserves the exact bytes so a
// caller can log them `.private` without re-encoding decisions here.
//
// `SPICE_PORT_EVENT_*` values (spice/protocol.h):
//     SPICE_PORT_EVENT_OPENED = 0, CLOSED = 1, BREAK = 2

/// `SPICE_MSG_PORT_*` — server → client message types on a port channel.
public enum PortServerMessage: UInt16, Sendable {
    /// `SPICE_MSG_PORT_INIT`.
    case initialize = 201
    /// `SPICE_MSG_PORT_EVENT`.
    case event = 202
}

/// `SPICE_MSGC_PORT_*` — client → server message types on a port channel.
public enum PortClientMessage: UInt16, Sendable {
    /// `SPICE_MSGC_PORT_EVENT`.
    case event = 201
}

/// `SPICE_PORT_EVENT_*` (spice/protocol.h).
public enum PortEventKind: UInt8, Sendable, CaseIterable {
    case opened = 0
    case closed = 1
    /// `SPICE_PORT_EVENT_BREAK`; clients may send only this event
    /// (spice-gtk asserts `event > CLOSED`).
    case `break` = 2
}

/// `SPICE_MSG_PORT_INIT` (201).
///
/// The name is kept as raw bytes: it is server-supplied text and callers log it
/// `.private`. `opened` is the port's open state; any non-zero byte counts as
/// open because the wire field is a C `gboolean`.
public struct PortInit: Sendable, Hashable {
    /// Safety cap for the port name. The only name in use is
    /// `org.spice-space.webdav.0` (22 bytes); anything near this cap is hostile.
    public static let maxNameBytes = 1024

    /// Exact name bytes without the trailing NUL.
    public let name: [UInt8]
    /// `opened`: 1 makes the port channel emit `OPENED`; 0 leaves it waiting.
    public let opened: Bool

    public init(name: [UInt8], opened: Bool) {
        self.name = name
        self.opened = opened
    }

    /// UTF-8 rendering for diagnostics. Invalid bytes are replaced, never fatal.
    public var nameString: String { String(decoding: name, as: UTF8.self) }

    /// Decodes the payload of `SPICE_MSG_PORT_INIT`.
    ///
    /// Both plausible `name_size` semantics are accepted:
    /// - including the NUL: `name_size` bytes end with `0`;
    /// - excluding the NUL: `name_size` name bytes are followed by a `0`.
    ///
    /// The NUL is always required, the name must not be empty, and the payload
    /// must end exactly after `opened` (no trailing bytes), so a corrupted size
    /// cannot silently shift the `opened` byte into a name.
    public init(decoding payload: [UInt8]) throws(WireError) {
        var reader = ByteReader(payload)
        let declaredSize = try reader.readU32()
        let size = Int(declaredSize)
        guard size > 0 else { throw .invalidValue("port name size 0") }
        // The declared size counts name bytes and, in the including-NUL form, the
        // terminator itself; both layouts stay within `maxNameBytes + 1`.
        guard size <= Self.maxNameBytes + 1 else { throw .limitExceeded("port name \(size)") }
        guard size <= reader.remaining else {
            throw .truncated(needed: size, available: reader.remaining)
        }

        let start = reader.offset
        let raw = Array(payload[start ..< start + size])
        let consumed: Int
        if raw.last == 0 {
            // Form A: name_size includes the NUL terminator.
            self.name = Array(raw.dropLast())
            consumed = size
        } else {
            // Form B: name_size excludes the NUL, which follows the name.
            guard reader.remaining > size else {
                throw .truncated(needed: size + 1, available: reader.remaining)
            }
            guard payload[start + size] == 0 else {
                throw .invalidValue("port name missing NUL terminator")
            }
            self.name = raw
            consumed = size + 1
        }
        guard !self.name.isEmpty else { throw .invalidValue("port name is empty") }
        guard self.name.count <= Self.maxNameBytes else {
            throw .limitExceeded("port name \(self.name.count)")
        }

        try reader.skip(consumed)
        let openedByte = try reader.readU8()
        guard reader.isAtEnd else {
            throw .invalidValue("trailing bytes after port init")
        }
        self.opened = openedByte != 0
    }
}

/// `SPICE_MSG_PORT_EVENT` (202) / `SPICE_MSGC_PORT_EVENT` (201) payload:
/// a single `uint8 event`.
public struct PortEvent: Sendable, Hashable {
    public let kind: PortEventKind

    public init(kind: PortEventKind) {
        self.kind = kind
    }

    /// Decodes the one-byte payload. Unknown event values are rejected rather
    /// than mapped to a default: silently treating them as `opened`/`closed`
    /// would change serving state on corrupt input.
    public init(decoding payload: [UInt8]) throws(WireError) {
        var reader = ByteReader(payload)
        let raw = try reader.readU8()
        guard reader.isAtEnd else { throw .invalidValue("trailing bytes after port event") }
        guard let kind = PortEventKind(rawValue: raw) else {
            throw .invalidValue("port event \(raw)")
        }
        self.kind = kind
    }

    /// Encodes the client → server message; the webdav channel only ever sends
    /// `BREAK` today (spice-gtk never sends an event at all).
    public func encode() -> SpiceMessage {
        SpiceMessage(type: PortClientMessage.event.rawValue, payload: [kind.rawValue])
    }
}
