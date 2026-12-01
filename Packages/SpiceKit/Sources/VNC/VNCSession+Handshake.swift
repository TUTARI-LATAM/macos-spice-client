import Foundation

/// Security-type selection shared by the handshake and its unit tests.
enum RFBSecurityNegotiation {
    /// Chooses the security type for RFB 3.7+.
    ///
    /// Preference: VNC Authentication when the server offers it and a usable password
    /// is configured, otherwise None. A server that only offers VNC Authentication
    /// without a configured password is an error (the client cannot answer the
    /// challenge). Types that are not implemented are ignored.
    static func select(offered: [UInt8], hasPassword: Bool) throws -> RFBSecurityType {
        let types = Set(offered)
        if hasPassword, types.contains(RFBSecurityType.vncAuthentication.rawValue) {
            return .vncAuthentication
        }
        if types.contains(RFBSecurityType.none.rawValue) {
            return .none
        }
        if types.contains(RFBSecurityType.vncAuthentication.rawValue) {
            throw VNCError.authenticationRequired
        }
        throw VNCError.unsupportedSecurityTypes(offered)
    }
}

extension VNCSession {
    /// Handshake: ProtocolVersion → Security → SecurityResult → ClientInit → ServerInit,
    /// then SetPixelFormat, SetEncodings and the first (non-incremental) update request.
    func performHandshake() async throws {
        let serverVersion: RFBProtocolVersion
        do {
            serverVersion = try RFBProtocolVersion.decode(try await readExactly(12))
        } catch let error as RFBDecodingError {
            throw VNCError.invalidProtocolVersion(String(describing: error))
        }
        guard let version = RFBProtocolVersion.negotiate(forServerVersion: serverVersion) else {
            throw VNCError.unsupportedProtocolVersion("\(serverVersion)")
        }
        try await write(version.wireData)

        let securityType = try await negotiateSecurity(version: version)
        switch securityType {
        case .vncAuthentication:
            try await authenticateVNC(version: version)
        case .none:
            // RFB 3.3 and 3.7 skip SecurityResult for the None type; 3.8 always sends it.
            if version >= .v3_8 {
                try await readSecurityResult(version: version)
            }
        }

        try await write(Data([configuration.shared ? 1 : 0]))

        let serverInit = try await readServerInit()
        let width = serverInit.width
        let height = serverInit.height
        let framebuffer: VNCFramebuffer
        do {
            framebuffer = try VNCFramebuffer(
                width: width,
                height: height,
                maxDimension: configuration.maxFramebufferDimension,
                maxBytes: configuration.maxFramebufferBytes
            )
        } catch let error as VNCError {
            throw error
        } catch {
            throw VNCError.framebufferTooLarge(width: width, height: height)
        }
        self.framebuffer = framebuffer
        info = VNCSessionInfo(
            protocolVersion: version,
            securityType: securityType,
            width: width,
            height: height,
            serverName: serverInit.name,
            serverPixelFormat: serverInit.pixelFormat,
            pixelFormat: .bgra32,
            shared: configuration.shared
        )

        try await write(RFBMessages.setPixelFormat(.bgra32))
        try await write(RFBMessages.setEncodings(RFBEncoding.requested))
        try await write(
            RFBMessages.framebufferUpdateRequest(
                incremental: false,
                x: 0,
                y: 0,
                width: width,
                height: height
            )
        )
    }

    // MARK: - Security

    private func negotiateSecurity(version: RFBProtocolVersion) async throws -> RFBSecurityType {
        let passwordUsable = configuration.password.map { !$0.isEmpty } ?? false
        if version >= .v3_7 {
            let count = Int(try await readU8())
            if count == 0 {
                throw VNCError.serverRefused(reason: try await readReason())
            }
            let offered = [UInt8](try await readExactly(count))
            let selected = try RFBSecurityNegotiation.select(offered: offered, hasPassword: passwordUsable)
            try await write(Data([selected.rawValue]))
            return selected
        } else {
            let rawType = try await readU32()
            if rawType == 0 {
                throw VNCError.serverRefused(reason: try await readReason())
            }
            guard rawType <= UInt32(UInt8.max),
                  let selected = RFBSecurityType(rawValue: UInt8(truncatingIfNeeded: rawType)) else {
                throw VNCError.unsupportedSecurityTypes([UInt8(truncatingIfNeeded: rawType)])
            }
            switch selected {
            case .none:
                return .none
            case .vncAuthentication:
                guard passwordUsable else { throw VNCError.authenticationRequired }
                return .vncAuthentication
            }
        }
    }

    private func authenticateVNC(version: RFBProtocolVersion) async throws {
        let challenge = try await readExactly(16)
        guard let password = configuration.password, !password.isEmpty else {
            throw VNCError.authenticationRequired
        }
        let response = try VNCDES.challengeResponse(password: password, challenge: challenge)
        try await write(response)
        try await readSecurityResult(version: version)
    }

    private func readSecurityResult(version: RFBProtocolVersion) async throws {
        let status = try await readU32()
        guard status != 0 else { return }
        var reason: String?
        if version >= .v3_8 {
            reason = try await readReason()
        }
        switch status {
        case 1:
            throw VNCError.authenticationFailed(reason: reason)
        case 2:
            throw VNCError.authenticationFailed(reason: reason ?? "too many attempts")
        default:
            throw VNCError.authenticationFailed(reason: reason)
        }
    }

    // MARK: - ServerInit

    private struct ServerInit {
        let width: Int
        let height: Int
        let pixelFormat: RFBPixelFormat
        let name: String
    }

    private func readServerInit() async throws -> ServerInit {
        var reader = RFBByteReader(try await readExactly(24))
        let width: Int
        let height: Int
        let pixelFormat: RFBPixelFormat
        let nameLength: Int
        do {
            width = Int(try reader.readU16())
            height = Int(try reader.readU16())
            pixelFormat = try RFBPixelFormat(decoding: &reader)
            nameLength = Int(try reader.readU32())
        } catch {
            throw VNCError.protocolError("ServerInit: \(error)")
        }
        guard width > 0, height > 0,
              width <= configuration.maxFramebufferDimension,
              height <= configuration.maxFramebufferDimension else {
            throw VNCError.framebufferTooLarge(width: width, height: height)
        }
        guard nameLength <= VNCLimits.maxServerNameBytes else {
            throw VNCError.protocolError("ServerInit name is too long (\(nameLength) bytes)")
        }
        let nameData = try await readExactly(nameLength)
        // The protocol does not mandate an encoding; UTF-8 is recommended, so fall
        // back to Latin-1 for older servers instead of failing the connection.
        let name = String(data: nameData, encoding: .utf8)
            ?? String(data: nameData, encoding: .isoLatin1)
            ?? "VNC"
        return ServerInit(width: width, height: height, pixelFormat: pixelFormat, name: name)
    }

    // MARK: - Small reads

    func readU8() async throws -> UInt8 {
        guard let byte = try await readExactly(1).first else {
            throw VNCError.connectionClosed
        }
        return byte
    }

    func readU16() async throws -> UInt16 {
        let data = try await readExactly(2)
        return UInt16(data[data.startIndex]) << 8 | UInt16(data[data.startIndex + 1])
    }

    func readU32() async throws -> UInt32 {
        let data = try await readExactly(4)
        let start = data.startIndex
        return UInt32(data[start]) << 24
            | UInt32(data[start + 1]) << 16
            | UInt32(data[start + 2]) << 8
            | UInt32(data[start + 3])
    }

    func readS32() async throws -> Int32 {
        Int32(bitPattern: try await readU32())
    }

    /// Reads and discards `count` bytes in bounded chunks (never one huge allocation).
    func discard(_ count: Int) async throws {
        var remaining = count
        while remaining > 0 {
            let chunk = min(remaining, VNCLimits.maxRawChunkBytes)
            _ = try await readExactly(chunk)
            remaining -= chunk
        }
    }

    /// Reads a length-prefixed reason string (security failures and 3.7+ refusals).
    func readReason() async throws -> String {
        let length = Int(try await readU32())
        guard length <= VNCLimits.maxReasonBytes else {
            throw VNCError.protocolError("server reason string is too long (\(length) bytes)")
        }
        let data = try await readExactly(length)
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .isoLatin1)
            ?? ""
    }
}
