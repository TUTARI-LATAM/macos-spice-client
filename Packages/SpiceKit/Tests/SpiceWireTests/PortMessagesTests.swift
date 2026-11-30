import Testing
import SpiceWire

/// `SPICE_MSG_PORT_INIT` / `SPICE_MSG_PORT_EVENT` and `SPICE_MSGC_PORT_EVENT`
/// codecs. The name-size semantics are the open question U1 in
/// docs/review/05-webdav.md, so *both* wire layouts are pinned here.
@Suite("Port messages")
struct PortMessagesTests {
    private static let webdavName = "org.spice-space.webdav.0"

    /// Form A: `name_size` includes the trailing NUL (spice-common generated code).
    private static func initPayloadIncludingNUL(_ name: [UInt8], opened: UInt8) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeU32(UInt32(name.count + 1))
        writer.writeBytes(name)
        writer.writeU8(0)
        writer.writeU8(opened)
        return writer.bytes
    }

    /// Form B: `name_size` excludes the NUL, which still follows on the wire.
    private static func initPayloadExcludingNUL(_ name: [UInt8], opened: UInt8) -> [UInt8] {
        var writer = ByteWriter()
        writer.writeU32(UInt32(name.count))
        writer.writeBytes(name)
        writer.writeU8(0)
        writer.writeU8(opened)
        return writer.bytes
    }

    @Test func initDecodesNameSizeIncludingNUL() throws {
        let name = Array(Self.webdavName.utf8)
        let message = try PortInit(decoding: Self.initPayloadIncludingNUL(name, opened: 1))
        #expect(message.name == name)
        #expect(message.nameString == Self.webdavName)
        #expect(message.opened)
    }

    @Test func initDecodesNameSizeExcludingNUL() throws {
        let name = Array(Self.webdavName.utf8)
        let message = try PortInit(decoding: Self.initPayloadExcludingNUL(name, opened: 0))
        #expect(message.name == name)
        #expect(message.nameString == Self.webdavName)
        #expect(!message.opened)
    }

    @Test func initTreatsAnyNonZeroOpenedAsOpen() throws {
        let name = Array("port".utf8)
        #expect(try PortInit(decoding: Self.initPayloadIncludingNUL(name, opened: 0x02)).opened)
        #expect(try PortInit(decoding: Self.initPayloadIncludingNUL(name, opened: 0xFF)).opened)
        #expect(!(try PortInit(decoding: Self.initPayloadIncludingNUL(name, opened: 0)).opened))
    }

    @Test func initPreservesExactNameBytes() throws {
        // Server-supplied names are opaque bytes; never re-encode or normalize.
        let name: [UInt8] = [0xFF, 0xFE, 0x80, 0x41]
        let message = try PortInit(decoding: Self.initPayloadIncludingNUL(name, opened: 1))
        #expect(message.name == name)
        #expect(message.nameString.contains("\u{FFFD}"))  // lossy, never crashes
    }

    @Test func initAcceptsOneByteName() throws {
        #expect(try PortInit(decoding: Self.initPayloadIncludingNUL([0x41], opened: 1)).name == [0x41])
        #expect(try PortInit(decoding: Self.initPayloadExcludingNUL([0x41], opened: 1)).name == [0x41])
    }

    @Test func initAcceptsMaximumName() throws {
        let name = [UInt8](repeating: 0x41, count: PortInit.maxNameBytes)
        #expect(try PortInit(decoding: Self.initPayloadIncludingNUL(name, opened: 0)).name == name)
    }

    @Test func initRejectsEmptyName() {
        // Form A with name_size 1 means "the name is just the NUL".
        #expect(throws: WireError.invalidValue("port name is empty")) {
            try PortInit(decoding: [1, 0, 0, 0, 0, 1])
        }
        // Form B with name_size 0 is rejected before any name is read.
        #expect(throws: WireError.invalidValue("port name size 0")) {
            try PortInit(decoding: [0, 0, 0, 0, 0])
        }
    }

    @Test func initRejectsOversizedNameBeforeReading() {
        var writer = ByteWriter()
        writer.writeU32(UInt32(PortInit.maxNameBytes + 2))
        // No name bytes at all: the cap must fire before the truncation check,
        // otherwise a hostile header could drive a large allocation.
        #expect(throws: WireError.limitExceeded("port name 1026")) {
            try PortInit(decoding: writer.bytes)
        }
    }

    @Test func initRejectsTruncatedName() {
        var writer = ByteWriter()
        writer.writeU32(10)
        writer.writeBytes([0x61, 0x62, 0x63])
        #expect(throws: WireError.truncated(needed: 10, available: 3)) {
            try PortInit(decoding: writer.bytes)
        }
    }

    @Test func initRejectsMissingNUL() {
        // Excluding-NUL form where the byte after the name is not a NUL.
        var writer = ByteWriter()
        writer.writeU32(3)
        writer.writeBytes([0x61, 0x62, 0x63])
        writer.writeU8(0x21)
        writer.writeU8(1)
        #expect(throws: WireError.invalidValue("port name missing NUL terminator")) {
            try PortInit(decoding: writer.bytes)
        }

        // Excluding-NUL form with no room for the NUL byte itself.
        var short = ByteWriter()
        short.writeU32(3)
        short.writeBytes([0x61, 0x62, 0x63])
        #expect(throws: WireError.truncated(needed: 4, available: 3)) {
            try PortInit(decoding: short.bytes)
        }
    }

    @Test func initRejectsMissingOpenedByte() {
        var writer = ByteWriter()
        writer.writeU32(4)
        writer.writeBytes([0x61, 0x62, 0x63, 0])
        #expect(throws: WireError.truncated(needed: 1, available: 0)) {
            try PortInit(decoding: writer.bytes)
        }
    }

    @Test func initRejectsTrailingBytes() {
        var writer = ByteWriter()
        writer.writeU32(2)
        writer.writeBytes([0x61, 0])
        writer.writeU8(1)
        writer.writeU8(0xAB)
        #expect(throws: WireError.invalidValue("trailing bytes after port init")) {
            try PortInit(decoding: writer.bytes)
        }
    }

    @Test func initRejectsEmptyPayload() {
        #expect(throws: WireError.self) { try PortInit(decoding: []) }
    }

    @Test func eventDecodesAllKinds() throws {
        #expect(try PortEvent(decoding: [0]).kind == .opened)
        #expect(try PortEvent(decoding: [1]).kind == .closed)
        #expect(try PortEvent(decoding: [2]).kind == .break)
    }

    @Test func eventRejectsUnknownAndMalformedPayloads() {
        #expect(throws: WireError.invalidValue("port event 3")) { try PortEvent(decoding: [3]) }
        #expect(throws: WireError.invalidValue("trailing bytes after port event")) {
            try PortEvent(decoding: [0, 0])
        }
        #expect(throws: WireError.truncated(needed: 1, available: 0)) { try PortEvent(decoding: []) }
    }

    @Test func eventEncodesClientMessage() {
        let message = PortEvent(kind: .break).encode()
        #expect(message.type == PortClientMessage.event.rawValue)
        #expect(message.type == 201)
        #expect(message.payload == [PortEventKind.break.rawValue])
        #expect(message.payload == [2])
    }

    @Test func messageTypeNumbersMatchSpiceProtocol() {
        #expect(PortServerMessage.initialize.rawValue == 201)
        #expect(PortServerMessage.event.rawValue == 202)
        #expect(PortClientMessage.event.rawValue == 201)
        #expect(PortEventKind.opened.rawValue == 0)
        #expect(PortEventKind.closed.rawValue == 1)
        #expect(PortEventKind.break.rawValue == 2)
    }
}
