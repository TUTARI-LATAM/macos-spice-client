import Foundation
import Testing
@testable import VNC

@Suite("RFB wire encoders and decoders")
struct RFBWireTests {
    @Test("reader is big-endian and bounds-checked")
    func reader() throws {
        var reader = RFBByteReader(Data([0x01, 0x02, 0x03, 0x04, 0xFF, 0xFF, 0xFF, 0xFE]))
        #expect(try reader.readU16() == 0x0102)
        #expect(try reader.readU16() == 0x0304)
        #expect(try reader.readS32() == -2)
        #expect(reader.isAtEnd)
        #expect(throws: RFBDecodingError.self) { try reader.readU8() }
    }

    @Test("reader rejects truncated fields and reports the shortfall")
    func readerTruncation() {
        var reader = RFBByteReader(Data([0x01]))
        #expect(throws: RFBDecodingError.self) { try reader.readU32() }
        var short = RFBByteReader(Data([0x01, 0x02, 0x03]))
        do {
            _ = try short.readU32()
            Issue.record("expected truncation")
        } catch let error as RFBDecodingError {
            #expect(error == .truncated(needed: 4, available: 3))
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("writer emits big-endian integers")
    func writer() {
        var writer = RFBByteWriter()
        writer.writeU8(0xAB)
        writer.writeU16(0x1234)
        writer.writeU32(0xDEAD_BEEF)
        writer.writeS32(-2)
        writer.writeZeros(2)
        #expect([UInt8](writer.data) == [0xAB, 0x12, 0x34, 0xDE, 0xAD, 0xBE, 0xEF, 0xFF, 0xFF, 0xFF, 0xFE, 0, 0])
    }

    @Test("BGRA pixel format round-trips and validates")
    func pixelFormat() throws {
        var writer = RFBByteWriter()
        RFBPixelFormat.bgra32.encode(to: &writer)
        #expect(writer.count == 16)
        #expect([UInt8](writer.data) == [
            32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0,
        ])
        var reader = RFBByteReader(writer.data)
        let decoded = try RFBPixelFormat(decoding: &reader)
        #expect(decoded == .bgra32)
        #expect(decoded.bitsPerPixel == 32)
        #expect(decoded.bytesPerPixel == 4)
    }

    @Test("invalid pixel formats are rejected")
    func invalidPixelFormat() {
        var badBits = RFBByteWriter()
        badBits.writeU8(9)
        badBits.writeU8(8)
        badBits.writeZeros(14)
        var reader1 = RFBByteReader(badBits.data)
        #expect(throws: RFBDecodingError.self) { try RFBPixelFormat(decoding: &reader1) }

        var badDepth = RFBByteWriter()
        badDepth.writeU8(16)
        badDepth.writeU8(24)
        badDepth.writeZeros(14)
        var reader2 = RFBByteReader(badDepth.data)
        #expect(throws: RFBDecodingError.self) { try RFBPixelFormat(decoding: &reader2) }
    }

    @Test("SetPixelFormat message layout")
    func setPixelFormatMessage() {
        let message = RFBMessages.setPixelFormat(.bgra32)
        #expect([UInt8](message) == [
            0, 0, 0, 0,
            32, 24, 0, 1,
            0, 255, 0, 255, 0, 255,
            16, 8, 0,
            0, 0, 0,
        ])
        #expect(message.count == 20)
    }

    @Test("SetEncodings requests Raw, CopyRect, DesktopSize and ExtendedClipboard")
    func setEncodingsMessage() {
        let message = RFBMessages.setEncodings(RFBEncoding.requested)
        #expect([UInt8](message) == [
            2, 0, 0, 4,
            0x00, 0x00, 0x00, 0x00,
            0x00, 0x00, 0x00, 0x01,
            0xFF, 0xFF, 0xFF, 0x21, // -223 DesktopSize
            0xC0, 0xA1, 0xE5, 0xCE, // Extended Clipboard pseudo-encoding
        ])
        #expect(RFBEncoding.extendedClipboard.rawValue == Int32(bitPattern: 0xC0A1_E5CE))
    }

    @Test("framebuffer, key and pointer message layouts")
    func inputMessages() {
        #expect([UInt8](RFBMessages.framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: 4, height: 3))
            == [3, 0, 0, 0, 0, 0, 0, 4, 0, 3])
        #expect([UInt8](RFBMessages.framebufferUpdateRequest(incremental: true, x: 1, y: 2, width: 3, height: 4))
            == [3, 1, 0, 1, 0, 2, 0, 3, 0, 4])
        #expect([UInt8](RFBMessages.keyEvent(keysym: 0xFF0D, down: true))
            == [4, 1, 0, 0, 0, 0, 0xFF, 0x0D])
        #expect([UInt8](RFBMessages.pointerEvent(x: 2, y: 3, buttonMask: 1))
            == [5, 1, 0, 2, 0, 3])
    }

    @Test("legacy and extended ClientCutText layouts")
    func cutTextMessages() {
        #expect([UInt8](RFBMessages.clientCutText(Data("abc".utf8)))
            == [6, 0, 0, 0, 0, 0, 0, 3, 0x61, 0x62, 0x63])
        #expect([UInt8](RFBMessages.extendedClientCutText(Data([1, 2])))
            == [6, 0, 0, 0, 0xFF, 0xFF, 0xFF, 0xFE, 1, 2])
    }

    @Test("SetEncodings clamps an oversized encoding list to UInt16")
    func setEncodingsLimit() {
        let many = Array(repeating: RFBEncoding.raw, count: 70_000)
        let message = RFBMessages.setEncodings(many)
        #expect(message.count == 4 + Int(UInt16.max) * 4)
    }
}
