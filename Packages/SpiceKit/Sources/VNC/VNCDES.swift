import Foundation

#if canImport(CommonCrypto)
import CommonCrypto

/// VNC Authentication challenge/response (RFB 3.3–3.8, security type 2).
///
/// The server sends 16 random bytes; the client encrypts them with DES in ECB mode
/// using the user's password as the key. Two details are easy to get wrong and are
/// covered by tests:
///
/// - the password is truncated to 8 bytes (or zero-padded) before use;
/// - each password byte is **bit-reversed** before it becomes a DES key byte.
///   RFB treats the lowest bit as the first key bit, which is the opposite of the
///   DES key-schedule convention (rfbproto.rst, "VNC Authentication").
///
/// Only CommonCrypto is used (no third-party crypto); empty or all-zero passwords
/// are rejected before a response is produced.
enum VNCDES {
    /// Encrypts the 16-byte challenge and returns the 16-byte response.
    ///
    /// - Throws: ``VNCError/emptyPassword`` for an empty/weak password,
    ///   ``VNCError/cryptoFailure`` if DES fails.
    static func challengeResponse(password: String, challenge: Data) throws -> Data {
        guard challenge.count == 16 else {
            throw VNCError.protocolError("VNC challenge must be 16 bytes, got \(challenge.count)")
        }
        let key = try desKey(fromPassword: password)
        var output = Data(count: challenge.count)
        let status = output.withUnsafeMutableBytes { outputBuffer -> CCCryptorStatus in
            key.withUnsafeBytes { keyBuffer in
                challenge.withUnsafeBytes { challengeBuffer in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmDES),
                        CCOptions(kCCOptionECBMode),
                        keyBuffer.baseAddress,
                        key.count,
                        nil,
                        challengeBuffer.baseAddress,
                        challenge.count,
                        outputBuffer.baseAddress,
                        outputBuffer.count,
                        nil
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw VNCError.cryptoFailure
        }
        return output
    }

    /// Builds the 8-byte DES key from a VNC password (truncate or zero-pad, then
    /// reverse the bits of every byte).
    static func desKey(fromPassword password: String) throws -> [UInt8] {
        let passwordBytes = Array(password.utf8.prefix(8))
        guard !passwordBytes.isEmpty, passwordBytes.contains(where: { $0 != 0 }) else {
            throw VNCError.emptyPassword
        }
        var key = [UInt8](repeating: 0, count: 8)
        for index in 0..<8 {
            let byte = index < passwordBytes.count ? passwordBytes[index] : 0
            key[index] = reverseBits(byte)
        }
        return key
    }

    /// Reverses the bit order of one byte (0b1100_0001 → 0b1000_0011).
    static func reverseBits(_ byte: UInt8) -> UInt8 {
        var source = byte
        var reversed: UInt8 = 0
        for _ in 0..<8 {
            reversed = (reversed << 1) | (source & 1)
            source >>= 1
        }
        return reversed
    }
}
#else
/// VNC Authentication is macOS-only in this milestone (CommonCrypto is unavailable).
enum VNCDES {
    static func challengeResponse(password: String, challenge: Data) throws -> Data {
        throw VNCError.cryptoUnavailable
    }

    static func desKey(fromPassword password: String) throws -> [UInt8] {
        throw VNCError.cryptoUnavailable
    }

    static func reverseBits(_ byte: UInt8) -> UInt8 {
        var source = byte
        var reversed: UInt8 = 0
        for _ in 0..<8 {
            reversed = (reversed << 1) | (source & 1)
            source >>= 1
        }
        return reversed
    }
}
#endif
