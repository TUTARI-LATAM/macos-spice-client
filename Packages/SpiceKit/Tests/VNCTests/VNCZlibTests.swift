import Foundation
import Testing
@testable import VNC

@Suite("VNC zlib codec")
struct VNCZlibTests {
    /// `zlib.compress(b"Hola, ...", 9)` from Python (RFC 1950 stream).
    private let pythonFixtureHex = "78da014400bbff486f6c612c20c2bf7175c3a92074616c3f20c3b1616e64c3ba20e2809420c3a1c3a9c3adc3b3c3ba20c39c6ec3af63c3b664c3a90a736567756e6461206cc3ad6e65610a971a2227"
    private let spanishText = "Hola, ¿qué tal? ñandú — áéíóú Ünïcödé\nsegunda línea\n"

    @Test("round-trips UTF-8 Spanish text through an RFC 1950 stream")
    func roundTripSpanish() throws {
        let input = Data(spanishText.utf8)
        let compressed = try VNCZlib.compress(input)
        #expect(compressed.count > 2)
        #expect(compressed[compressed.startIndex] == 0x78)
        #expect(VNCZlib.zlibHeaderLength(compressed) == 2)
        let restored = try VNCZlib.decompress(compressed, maxOutput: 1_048_576)
        #expect(restored == input)
    }

    @Test("decompresses a stream produced by an external zlib implementation")
    func pythonFixture() throws {
        let fixture = Data(hexString: pythonFixtureHex)
        let restored = try VNCZlib.decompress(fixture, maxOutput: 1_048_576)
        #expect(restored == Data(spanishText.utf8))
    }

    @Test("compressed output is standard zlib: Apple's raw-deflate decoder accepts the body")
    func appleDeflateCompatibility() throws {
        let input = Data("abcdefghijklmnopqrstuvwxyz0123456789".utf8)
        let compressed = try VNCZlib.compress(input)
        let body = Data(compressed.dropFirst(2).dropLast(4))
        let inflated = try (body as NSData).decompressed(using: .zlib) as Data
        #expect(inflated == input)
    }

    @Test("accepts a bare DEFLATE stream without the RFC 1950 wrapper")
    func rawDeflate() throws {
        let input = Data(repeating: 0x41, count: 4096)
        let compressed = try VNCZlib.compress(input)
        let rawBody = Data(compressed.dropFirst(2).dropLast(4))
        let restored = try VNCZlib.decompress(rawBody, maxOutput: 100_000)
        #expect(restored == input)
    }

    @Test("inflate stops at the output bound (zip-bomb protection)")
    func outputBound() throws {
        let bomb = try VNCZlib.compress(Data(repeating: 0, count: 1_048_576))
        #expect(throws: VNCError.self) {
            try VNCZlib.decompress(bomb, maxOutput: 1024)
        }
    }

    @Test("rejects truncated and corrupt streams")
    func corruptStreams() throws {
        let compressed = try VNCZlib.compress(Data("hello hello hello".utf8))
        #expect(throws: VNCError.self) {
            try VNCZlib.decompress(Data(compressed.dropLast(8)), maxOutput: 1024)
        }
        #expect(throws: VNCError.self) {
            try VNCZlib.decompress(Data(), maxOutput: 1024)
        }
        #expect(throws: VNCError.self) {
            try VNCZlib.decompress(Data([0x00, 0x01, 0x02, 0x03]), maxOutput: 1024)
        }
    }

    @Test("Adler-32 matches the reference values")
    func adler32() {
        #expect(VNCZlib.adler32(Data()) == 1)
        #expect(VNCZlib.adler32(Data("Wikipedia".utf8)) == 0x11E6_0398)
    }

    @Test("zlib header detection")
    func headerDetection() {
        #expect(VNCZlib.zlibHeaderLength(Data([0x78, 0x9C])) == 2)
        #expect(VNCZlib.zlibHeaderLength(Data([0x78, 0xDA])) == 2)
        #expect(VNCZlib.zlibHeaderLength(Data([0x78, 0x9D])) == nil) // bad check bits
        #expect(VNCZlib.zlibHeaderLength(Data([0x00, 0x00])) == nil)
    }
}

extension Data {
    /// Builds bytes from a lowercase hex string (test fixture helper).
    init(hexString: String) {
        var bytes: [UInt8] = []
        var index = hexString.startIndex
        while index < hexString.endIndex, hexString.distance(from: index, to: hexString.endIndex) >= 2 {
            let next = hexString.index(index, offsetBy: 2)
            if let byte = UInt8(hexString[index..<next], radix: 16) {
                bytes.append(byte)
            }
            index = next
        }
        self.init(bytes)
    }
}
