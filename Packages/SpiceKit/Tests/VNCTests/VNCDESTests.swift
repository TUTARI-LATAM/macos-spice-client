import Foundation
import Testing
@testable import VNC

@Suite("VNC DES authentication")
struct VNCDESTests {
    /// Password "password", challenge 00..0f, DES ECB with the RFB bit-reversed key.
    private let expectedResponse = Data([
        0xB8, 0x66, 0x92, 0x41, 0x25, 0xC8, 0xEE, 0xBB,
        0x9D, 0xEB, 0xC1, 0xDB, 0x61, 0xC5, 0x38, 0xE2,
    ])

    @Test("known challenge/response vector")
    func knownVector() throws {
        let response = try VNCDES.challengeResponse(password: "password", challenge: TestServer.challenge)
        #expect(response == expectedResponse)
    }

    @Test("bit reversal reverses the byte order")
    func bitReversal() {
        #expect(VNCDES.reverseBits(0b1100_0001) == 0b1000_0011)
        #expect(VNCDES.reverseBits(0x00) == 0x00)
        #expect(VNCDES.reverseBits(0xFF) == 0xFF)
        #expect(VNCDES.reverseBits(0x01) == 0x80)
        #expect(VNCDES.reverseBits(0x80) == 0x01)
    }

    @Test("password is truncated to 8 bytes and padded with zeroes")
    func keyPaddingAndTruncation() throws {
        #expect(try VNCDES.desKey(fromPassword: "abc") == [0x86, 0x46, 0xC6, 0, 0, 0, 0, 0])
        #expect(try VNCDES.desKey(fromPassword: "123456789") == [
            0x8C, 0x4C, 0xCC, 0x2C, 0xAC, 0x6C, 0xEC, 0x1C,
        ])
    }

    @Test("empty and all-zero passwords are rejected before DES")
    func weakPasswords() {
        #expect(throws: VNCError.self) {
            try VNCDES.challengeResponse(password: "", challenge: TestServer.challenge)
        }
        #expect(throws: VNCError.self) {
            try VNCDES.challengeResponse(password: "\0\0", challenge: TestServer.challenge)
        }
    }

    @Test("challenge must be exactly 16 bytes")
    func challengeLength() {
        #expect(throws: VNCError.self) {
            try VNCDES.challengeResponse(password: "password", challenge: Data(repeating: 0, count: 8))
        }
    }
}
