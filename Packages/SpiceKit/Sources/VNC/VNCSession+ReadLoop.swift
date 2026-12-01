import Foundation

/// Pseudo-encodings that the client does not request but must be able to skip safely
/// if a server sends them anyway (their payload size is derivable from the rectangle).
private enum RFBUnrequestedPseudoEncoding {
    static let lastRect: Int32 = -224
    static let cursor: Int32 = -239
    static let xCursor: Int32 = -240
}

extension VNCSession {
    /// Pumps server messages until the session closes or the stream fails.
    func runReadLoop() async {
        do {
            while state == .connected, !Task.isCancelled {
                let messageType = try await readU8()
                try await handleServerMessage(messageType)
            }
            await terminate(nil)
        } catch let error as VNCError {
            await terminate(error)
        } catch let error as RFBDecodingError {
            await terminate(.protocolError(String(describing: error)))
        } catch {
            await terminate(VNCError.map(error))
        }
    }

    private func handleServerMessage(_ rawType: UInt8) async throws {
        guard let type = RFBServerMessageType(rawValue: rawType) else {
            // Unknown messages have unknown length, so protocol sync cannot be kept.
            throw VNCError.protocolError("unsupported server message type \(rawType)")
        }
        switch type {
        case .framebufferUpdate:
            try await handleFramebufferUpdate()
        case .setColourMapEntries:
            // We always ask for true-colour, but parse the message for robustness.
            _ = try await readU8() // padding
            _ = try await readU16() // first colour
            let count = Int(try await readU16())
            try await discard(count * 6)
        case .bell:
            await eventChannel.send(.bell)
        case .serverCutText:
            try await handleServerCutText()
        case .endOfContinuousUpdates:
            break // We never enable continuous updates; ignore for compatibility.
        case .serverFence:
            _ = try await readExactly(3) // padding
            _ = try await readU32() // flags
            let length = Int(try await readU8())
            try await discard(length)
        case .xvpServerMessage:
            _ = try await readExactly(3) // padding, version, message code
        }
    }

    // MARK: - FramebufferUpdate

    private func handleFramebufferUpdate() async throws {
        _ = try await readU8() // padding
        let rectangleCount = Int(try await readU16())
        guard rectangleCount <= VNCLimits.maxRectanglesPerUpdate else {
            throw VNCError.protocolError("FramebufferUpdate has too many rectangles (\(rectangleCount))")
        }
        guard var surface = framebuffer else {
            throw VNCError.protocolError("FramebufferUpdate before ServerInit")
        }

        var dirtyRects: [VNCRect] = []
        var didResize = false

        for _ in 0..<rectangleCount {
            let (rectangle, encoding) = try await readRectangleHeader()

            if encoding == RFBEncoding.desktopSize.wireValue {
                surface = try replaceFramebuffer(width: rectangle.width, height: rectangle.height)
                didResize = true
                dirtyRects.append(VNCRect(size: surface.size))
                continue
            }
            if encoding == RFBUnrequestedPseudoEncoding.cursor || encoding == RFBUnrequestedPseudoEncoding.xCursor {
                try await skipCursorPseudoRectangle(rectangle, encoding: encoding)
                continue
            }
            if encoding == RFBUnrequestedPseudoEncoding.lastRect {
                break // End-of-update marker; the declared count is only an upper bound.
            }

            switch encoding {
            case RFBEncoding.raw.wireValue:
                try await readRawRectangle(rectangle, into: surface)
            case RFBEncoding.copyRect.wireValue:
                try await readCopyRect(rectangle, into: surface)
            default:
                // We only request Raw/CopyRect; an unknown encoding has unknown length,
                // so the only safe action is to close the connection.
                throw VNCError.unsupportedEncoding(encoding)
            }
            if !rectangle.isEmpty {
                dirtyRects.append(rectangle)
            }
        }

        if !dirtyRects.isEmpty {
            frameSequence &+= 1
            let update = VNCFrameUpdate(
                framebuffer: surface,
                dirtyRects: dirtyRects,
                isResize: didResize,
                sequence: frameSequence
            )
            await eventChannel.send(.frame(update))
        }

        // Keep exactly one update request in flight. After a resize the next request
        // must be non-incremental: RFB invalidates the framebuffer contents.
        try await send(
            RFBMessages.framebufferUpdateRequest(
                incremental: !didResize,
                x: 0,
                y: 0,
                width: surface.width,
                height: surface.height
            )
        )
    }

    private func readRectangleHeader() async throws -> (VNCRect, Int32) {
        var reader = RFBByteReader(try await readExactly(12))
        do {
            let x = Int(try reader.readU16())
            let y = Int(try reader.readU16())
            let width = Int(try reader.readU16())
            let height = Int(try reader.readU16())
            let encoding = try reader.readS32()
            return (VNCRect(x: x, y: y, width: width, height: height), encoding)
        } catch {
            throw VNCError.protocolError("rectangle header: \(error)")
        }
    }

    private func readRawRectangle(_ rectangle: VNCRect, into surface: VNCFramebuffer) async throws {
        guard !rectangle.isEmpty else { return }
        guard rectangle.isContained(in: surface.size) else {
            throw VNCError.protocolError("raw rectangle outside the framebuffer")
        }
        let totalBytes = rectangle.width * rectangle.height * VNCFramebuffer.bytesPerPixel
        var offset = 0
        while offset < totalBytes {
            let chunk = min(VNCLimits.maxRawChunkBytes, totalBytes - offset)
            let pixels = try await readExactly(chunk)
            try surface.applyRawChunk(rect: rectangle, offset: offset, bytes: pixels)
            offset += chunk
        }
    }

    private func readCopyRect(_ rectangle: VNCRect, into surface: VNCFramebuffer) async throws {
        guard !rectangle.isEmpty else { return }
        guard rectangle.isContained(in: surface.size) else {
            throw VNCError.protocolError("CopyRect destination outside the framebuffer")
        }
        let sourceReader = RFBByteReader(try await readExactly(4))
        var reader = sourceReader
        let sourceX: Int
        let sourceY: Int
        do {
            sourceX = Int(try reader.readU16())
            sourceY = Int(try reader.readU16())
        } catch {
            throw VNCError.protocolError("CopyRect source: \(error)")
        }
        let source = VNCRect(x: sourceX, y: sourceY, width: rectangle.width, height: rectangle.height)
        guard source.isContained(in: surface.size) else {
            throw VNCError.protocolError("CopyRect source outside the framebuffer")
        }
        try surface.copyRect(destination: rectangle, source: source)
    }

    /// Replaces the framebuffer after a `DesktopSize` pseudo-rectangle.
    private func replaceFramebuffer(width: Int, height: Int) throws -> VNCFramebuffer {
        guard width > 0, height > 0 else {
            throw VNCError.protocolError("DesktopSize with empty dimensions")
        }
        let surface: VNCFramebuffer
        do {
            surface = try VNCFramebuffer(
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
        framebuffer = surface
        return surface
    }

    /// Skips a cursor pseudo-rectangle we never requested, using its derivable size.
    private func skipCursorPseudoRectangle(_ rectangle: VNCRect, encoding: Int32) async throws {
        guard rectangle.width <= VNCLimits.maxCursorDimension,
              rectangle.height <= VNCLimits.maxCursorDimension else {
            throw VNCError.protocolError("cursor pseudo-rectangle is too large")
        }
        let rowBytes = (rectangle.width + 7) / 8
        let payloadBytes: Int
        if encoding == RFBUnrequestedPseudoEncoding.cursor {
            payloadBytes = rectangle.width * rectangle.height * VNCFramebuffer.bytesPerPixel
                + rowBytes * rectangle.height
        } else {
            payloadBytes = rectangle.width == 0 || rectangle.height == 0
                ? 0
                : 6 + 2 * rowBytes * rectangle.height
        }
        guard payloadBytes <= VNCLimits.maxCursorPayloadBytes else {
            throw VNCError.protocolError("cursor pseudo-rectangle payload is too large")
        }
        try await discard(payloadBytes)
    }
}
