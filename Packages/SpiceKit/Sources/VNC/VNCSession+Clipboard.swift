import Foundation

extension VNCSession {
    /// Offers local clipboard text to the guest (macOS → VNC).
    ///
    /// Uses the extended clipboard (`provide`, or `notify` followed by a `provide`
    /// when the server does not accept unsolicited text) once the server advertises
    /// the extension. Before that, a lossy ISO 8859-1 legacy `ClientCutText` is sent,
    /// and text that cannot be represented in Latin-1 is kept local until the extended
    /// path is available.
    ///
    /// - Throws: ``VNCError/clipboardTooLarge(bytes:)`` when the text exceeds
    ///   ``VNCConfiguration/maxClipboardTextBytes``; transport errors when the session
    ///   has already failed.
    public func setClipboardText(_ text: String) async throws {
        guard configuration.clipboardEnabled else { return }
        _ = try requireConnected()

        let normalized = VNCClipboardText.normalizeIncoming(text)
        let byteCount = normalized.utf8.count + 1
        guard byteCount <= configuration.maxClipboardTextBytes else {
            throw VNCError.clipboardTooLarge(bytes: byteCount)
        }
        localClipboardText = normalized

        // Echo suppression: the UI writes guest clipboard events to the Mac
        // pasteboard, whose change notification calls us back with the same text.
        if normalized == lastReceivedClipboard { return }
        if normalized == lastSentClipboard || normalized == lastNotifiedClipboard { return }

        if extendedClipboardSupported {
            try await offerLocalClipboard(normalized, force: false)
        } else {
            try await sendLegacyClientCutText(normalized)
        }
    }

    // MARK: - Server → client

    /// Handles a `ServerCutText` message (legacy ISO 8859-1 or extended clipboard).
    func handleServerCutText() async throws {
        _ = try await readExactly(3) // padding
        let signedLength = try await readS32()

        if signedLength >= 0 {
            let length = Int(signedLength)
            guard length <= configuration.maxClipboardTextBytes else {
                // Preserve protocol sync for an oversized legacy paste: skip it when
                // reasonably sized, otherwise treat it as hostile and disconnect.
                guard length <= VNCLimits.maxDiscardableClipboardBytes else {
                    throw VNCError.protocolError("legacy ServerCutText is too large (\(length) bytes)")
                }
                try await discard(length)
                return
            }
            let data = try await readExactly(length)
            guard configuration.clipboardEnabled else { return }
            await deliverRemoteClipboard(VNCClipboardText.decodeLegacy(data))
            return
        }

        let payloadLength = signedLength == Int32.min ? Int.max : Int(-signedLength)
        guard payloadLength <= VNCLimits.maxClipboardPayloadBytes else {
            throw VNCError.protocolError("extended ServerCutText is too large (\(payloadLength) bytes)")
        }
        let payload = try await readExactly(payloadLength)
        guard configuration.clipboardEnabled else { return }

        let message: VNCExtendedClipboardMessage
        do {
            message = try VNCExtendedClipboardCodec.decode(
                payload,
                maxTextBytes: configuration.maxClipboardTextBytes,
                maxInflatedBytes: VNCLimits.maxClipboardInflatedBytes
            )
        } catch {
            // The message length was already consumed, so RFB synchronization is
            // intact. Malformed clipboard data is ignored instead of killing VDI.
            return
        }
        extendedClipboardSupported = true
        await handleExtendedClipboardMessage(message)
    }

    private func handleExtendedClipboardMessage(_ message: VNCExtendedClipboardMessage) async {
        switch message {
        case let .caps(formatSizes):
            extendedClipboardSupported = true
            serverAcceptsClipboardText = formatSizes[.text] != nil
            serverReceiveTextMax = formatSizes[.text] ?? 0
            do {
                if !clipboardCapsSent {
                    try await sendExtendedCaps()
                    clipboardCapsSent = true
                }
                // The legacy fallback may have been ignored by the server before it
                // advertised the extension; offer the current text again.
                if let text = localClipboardText, text != lastReceivedClipboard {
                    try await offerLocalClipboard(text, force: true)
                }
            } catch {
                // A failed write is reported by the read loop's send path.
            }

        case let .notify(formats):
            guard formats.contains(.text) else { return }
            do {
                try await requestRemoteClipboardText()
            } catch {
                // Reported by the write path.
            }

        case let .request(formats):
            guard formats.contains(.text) else { return }
            do {
                if let text = localClipboardText {
                    try await sendClipboardProvide(text)
                } else {
                    try await sendClipboardNotify()
                }
            } catch {
                // Reported by the write path.
            }

        case .peek:
            do {
                try await sendClipboardNotify()
            } catch {
                // Reported by the write path.
            }

        case let .provide(text):
            clipboardRequestOutstanding = false
            guard let text else { return }
            await deliverRemoteClipboard(text)
        }
    }

    /// Emits `.clipboardText` unless the text is an echo of what we already sent or
    /// delivered. Text is normalized to `\n` line endings for the macOS pasteboard.
    private func deliverRemoteClipboard(_ text: String) async {
        let normalized = VNCClipboardText.normalizeIncoming(text)
        if normalized == lastReceivedClipboard { return }
        if normalized == lastSentClipboard || normalized == lastNotifiedClipboard {
            // The guest echoed our own clipboard; remember it so later duplicates are
            // also suppressed, but do not bounce it back into the pasteboard.
            lastReceivedClipboard = normalized
            return
        }
        lastReceivedClipboard = normalized
        await eventChannel.send(.clipboardText(normalized))
    }

    // MARK: - Client → server

    private func offerLocalClipboard(_ text: String, force: Bool) async throws {
        guard serverAcceptsClipboardText else { return }
        let payloadBytes = text.utf8.count + 1
        if serverReceiveTextMax > 0, payloadBytes <= Int(serverReceiveTextMax) {
            try await sendClipboardProvide(text)
        } else {
            if !force, text == lastNotifiedClipboard { return }
            try await sendClipboardNotify()
            lastNotifiedClipboard = text
        }
    }

    private func sendLegacyClientCutText(_ text: String) async throws {
        guard let latin1 = VNCClipboardText.latin1Data(text) else {
            // Cannot be represented in ISO 8859-1. Keep it local; the extended
            // clipboard path becomes available as soon as the server advertises caps.
            return
        }
        try await send(RFBMessages.clientCutText(latin1))
        lastSentClipboard = text
    }

    private func sendExtendedCaps() async throws {
        let payload = VNCExtendedClipboardCodec.encodeCaps(
            textMaxBytes: UInt32(clamping: configuration.maxClipboardTextBytes)
        )
        try await send(RFBMessages.extendedClientCutText(payload))
    }

    private func requestRemoteClipboardText() async throws {
        guard !clipboardRequestOutstanding else { return }
        clipboardRequestOutstanding = true
        let payload = VNCExtendedClipboardCodec.encodeRequest(.text)
        try await send(RFBMessages.extendedClientCutText(payload))
    }

    private func sendClipboardNotify() async throws {
        let formats: VNCExtendedClipboardFlags = localClipboardText == nil ? [] : .text
        let payload = VNCExtendedClipboardCodec.encodeNotify(formats)
        try await send(RFBMessages.extendedClientCutText(payload))
    }

    private func sendClipboardProvide(_ text: String) async throws {
        let payload = try VNCExtendedClipboardCodec.encodeProvide(
            text: text,
            maxBytes: configuration.maxClipboardTextBytes
        )
        try await send(RFBMessages.extendedClientCutText(payload))
        lastSentClipboard = text
        lastNotifiedClipboard = nil
    }
}
