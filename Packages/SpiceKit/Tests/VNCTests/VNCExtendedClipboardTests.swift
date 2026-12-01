import Foundation
import Testing
@testable import VNC

@Suite("Extended clipboard codec")
struct VNCExtendedClipboardTests {
    private let maxText = 1_048_576
    private let maxInflated = 2_097_152

    @Test("caps round-trip advertises text with its maximum size")
    func capsRoundTrip() throws {
        let payload = VNCExtendedClipboardCodec.encodeCaps(textMaxBytes: 1_048_576)
        let message = try VNCExtendedClipboardCodec.decode(payload, maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        #expect(message == .caps(formatSizes: [.text: 1_048_576]))
    }

    @Test("caps decodes multiple formats in bit order")
    func capsMultipleFormats() throws {
        let flags = VNCExtendedClipboardFlags([.caps, .text, .rtf, .html]).rawValue
        var writer = RFBByteWriter()
        writer.writeU32(flags)
        writer.writeU32(100)
        writer.writeU32(200)
        writer.writeU32(300)
        let message = try VNCExtendedClipboardCodec.decode(
            writer.data,
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        )
        #expect(message == .caps(formatSizes: [.text: 100, .rtf: 200, .html: 300]))
    }

    @Test("provide round-trips UTF-8 Spanish text with CRLF normalization")
    func provideRoundTrip() throws {
        let payload = try VNCExtendedClipboardCodec.encodeProvide(
            text: "Hola, ¿qué tal? ñandú\nsegunda línea",
            maxBytes: maxText
        )
        let message = try VNCExtendedClipboardCodec.decode(
            payload,
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        )
        #expect(message == .provide(text: "Hola, ¿qué tal? ñandú\nsegunda línea"))
    }

    @Test("provide encodes text as UTF-8 NUL-terminated inside zlib")
    func provideWireFormat() throws {
        let text = "Hola, ñ"
        let payload = try VNCExtendedClipboardCodec.encodeProvide(text: text, maxBytes: maxText)
        var reader = RFBByteReader(payload)
        let flags = try reader.readU32()
        #expect(flags == VNCExtendedClipboardFlags([.text, .provide]).rawValue)
        let compressed = try reader.readData(count: reader.remaining)

        // The zlib stream contains a U32 size (UTF-8 + NUL, with CRLF line endings)
        // followed by the bytes themselves.
        let inflated = try VNCZlib.decompress(compressed, maxOutput: 1024)
        var body = RFBByteReader(inflated)
        let size = try body.readU32()
        let expected = Data((text + "\0").utf8)
        #expect(Int(size) == expected.count)
        let data = try body.readData(count: Int(size))
        #expect(data == expected)
        #expect(body.isAtEnd)
    }

    @Test("request, notify and peek round-trip")
    func actionsRoundTrip() throws {
        #expect(try VNCExtendedClipboardCodec.decode(
            VNCExtendedClipboardCodec.encodeRequest(.text),
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        ) == .request(.text))
        #expect(try VNCExtendedClipboardCodec.decode(
            VNCExtendedClipboardCodec.encodeNotify([.text, .rtf]),
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        ) == .notify([.text, .rtf]))
        #expect(try VNCExtendedClipboardCodec.decode(
            VNCExtendedClipboardCodec.encodeNotify([]),
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        ) == .notify([]))
        #expect(try VNCExtendedClipboardCodec.decode(
            VNCExtendedClipboardCodec.encodePeek(),
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        ) == .peek)
    }

    @Test("provide decodes hand-built wire data and skips unknown formats in order")
    func handBuiltProvide() throws {
        let textData = Data("hola\n".utf8) + Data([0])
        var body = RFBByteWriter()
        body.writeU32(UInt32(textData.count))
        body.writeData(textData)
        body.writeU32(3)
        body.writeData(Data([1, 2, 3])) // rtf bytes, ignored
        let compressed = try VNCZlib.compress(body.data)
        var payload = RFBByteWriter()
        payload.writeU32(VNCExtendedClipboardFlags([.text, .rtf, .provide]).rawValue)
        payload.writeData(compressed)

        let message = try VNCExtendedClipboardCodec.decode(
            payload.data,
            maxTextBytes: maxText,
            maxInflatedBytes: maxInflated
        )
        #expect(message == .provide(text: "hola\n"))
    }

    @Test("malformed payloads are rejected")
    func malformedPayloads() {
        // No flags word.
        #expect(throws: (any Error).self) {
            try VNCExtendedClipboardCodec.decode(Data([0, 0]), maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        }
        // Multiple actions.
        var multiple = RFBByteWriter()
        multiple.writeU32(VNCExtendedClipboardFlags([.request, .notify]).rawValue)
        #expect(throws: (any Error).self) {
            try VNCExtendedClipboardCodec.decode(multiple.data, maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        }
        // No action at all.
        var none = RFBByteWriter()
        none.writeU32(VNCExtendedClipboardFlags.text.rawValue)
        #expect(throws: (any Error).self) {
            try VNCExtendedClipboardCodec.decode(none.data, maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        }
        // Caps with trailing data.
        var trailing = RFBByteWriter()
        trailing.writeU32(VNCExtendedClipboardFlags([.caps, .text]).rawValue)
        trailing.writeU32(1)
        trailing.writeU8(0)
        #expect(throws: (any Error).self) {
            try VNCExtendedClipboardCodec.decode(trailing.data, maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        }
        // Provide whose compressed payload is not zlib.
        var garbage = RFBByteWriter()
        garbage.writeU32(VNCExtendedClipboardFlags([.text, .provide]).rawValue)
        garbage.writeData(Data([0xDE, 0xAD, 0xBE, 0xEF]))
        #expect(throws: (any Error).self) {
            try VNCExtendedClipboardCodec.decode(garbage.data, maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        }
    }

    @Test("provide size larger than the inflated stream is rejected")
    func oversizedDeclaredSize() throws {
        var body = RFBByteWriter()
        body.writeU32(1000)
        body.writeData(Data([0]))
        let compressed = try VNCZlib.compress(body.data)
        var payload = RFBByteWriter()
        payload.writeU32(VNCExtendedClipboardFlags([.text, .provide]).rawValue)
        payload.writeData(compressed)
        #expect(throws: (any Error).self) {
            try VNCExtendedClipboardCodec.decode(payload.data, maxTextBytes: maxText, maxInflatedBytes: maxInflated)
        }
    }

    @Test("text larger than the configured maximum is rejected")
    func textTooLarge() throws {
        let payload = try VNCExtendedClipboardCodec.encodeProvide(text: "abcdef", maxBytes: maxText)
        #expect(throws: VNCError.self) {
            try VNCExtendedClipboardCodec.decode(payload, maxTextBytes: 3, maxInflatedBytes: maxInflated)
        }
        #expect(throws: VNCError.self) {
            _ = try VNCExtendedClipboardCodec.encodeProvide(text: "abcdef", maxBytes: 3)
        }
    }

    @Test("legacy Latin-1 conversion and line ending normalization")
    func textConversion() {
        #expect(VNCClipboardText.latin1Data("Hola, ¿qué? ñ") == Data("Hola, ¿qué? ñ".unicodeScalars.map { UInt8($0.value) }))
        #expect(VNCClipboardText.latin1Data("emoji 😀") == nil)
        #expect(VNCClipboardText.normalizeIncoming("a\r\nb\rc\nd") == "a\nb\nc\nd")
        #expect(VNCClipboardText.extendedOutgoing("a\nb") == "a\r\nb")
        #expect(VNCClipboardText.decodeExtended(Data("hola\r\n".utf8) + Data([0])) == "hola\n")
        #expect(VNCClipboardText.decodeLegacy(Data([0x48, 0x6F, 0x6C, 0x61, 0xF1])) == "Holañ")
    }
}
