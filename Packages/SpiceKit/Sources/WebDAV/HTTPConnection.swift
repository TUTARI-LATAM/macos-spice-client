import Foundation

// Per-client HTTP/1.1 connection state machine.
//
// One guest HTTP connection (one webdav mux client_id) is served by exactly one
// `HTTPConnection`. It owns:
//  - incremental request-head parsing and body decoding (identity + chunked),
//  - `Expect: 100-continue` and keep-alive/close/pipelining policy,
//  - a bounded output queue that pulls response bodies lazily from an
//    `HTTPBodyStream`, so a large GET is not materialized in memory.
//
// The engine (`WebDAVServerCore`) is the only owner; the delegate does the
// filesystem work synchronously inside the owning actor.

final class HTTPConnection {
    /// Maximum bytes a response body may occupy in the output queue before
    /// back-pressure stops pulling more from the stream.
    static let maxOutputBufferBytes = 256 * 1024
    /// Response chunks handed to the channel are at most 64 KiB.
    static let maxOutputChunkBytes = 64 * 1024
    /// A single `read` from a body stream.
    static let streamReadBytes = 64 * 1024

    private enum Phase {
        case head
        case body(HTTPRequest, HTTPBodyDelivery, BodyState)
        case responding
        case closed
    }

    private enum BodyState {
        case identity(remaining: Int)
        case chunked(ChunkState, received: Int)
    }

    private enum ChunkState {
        case size
        case data(remaining: Int)
        case dataCRLF
        case trailers(consumed: Int)
    }

    private struct PendingResponse {
        var body: HTTPResponseBody
        var bodyDone: Bool
        var closeAfter: Bool
        var suppressBody: Bool
    }

    let clientID: Int64
    private let limits: HTTPLimits
    private weak var delegate: (any HTTPConnectionDelegate)?

    private var phase: Phase = .head
    private var input: [UInt8] = []
    private var inputStart = 0
    private var output: [UInt8] = []
    private var pendingResponse: PendingResponse?
    private var closed = false
    private var closeNotified = false

    /// When the first byte of an incomplete request head arrived; used for the
    /// slowloris/head deadline by the engine. `nil` when no partial head exists.
    private(set) var headDeadlineStart: Date?
    private(set) var lastInputAt: Date?
    /// Last time either request bytes arrived or response bytes were handed out.
    /// Used by the engine to time out a request that makes no progress at all
    /// (a stalled PUT body or a guest that stopped reading a large GET would
    /// otherwise hold a client slot, a file descriptor and possibly a temp file
    /// forever: neither the head nor the keep-alive idle deadline applies).
    private(set) var lastProgressAt: Date?

    init(clientID: Int64, limits: HTTPLimits, delegate: any HTTPConnectionDelegate) {
        self.clientID = clientID
        self.limits = limits
        self.delegate = delegate
    }

    // MARK: - State exposed to the engine

    var isClosed: Bool { closed }

    /// Closed and nothing left to hand to the channel: the engine emits EOF.
    var isFinished: Bool { closed && output.isEmpty }

    var pendingInputBytes: Int { input.count - inputStart }

    var hasPendingOutput: Bool { !output.isEmpty }

    var pendingOutputBytes: Int { output.count }

    /// Idle keep-alive between requests (no partial head, no response in flight).
    var isIdle: Bool {
        if case .head = phase { return !closed && pendingInputBytes == 0 && pendingResponse == nil }
        return false
    }

    var hasInFlightRequest: Bool { pendingResponse != nil }

    /// A request is being received or answered right now.
    var hasRequestInFlight: Bool {
        if pendingResponse != nil { return true }
        if case .body = phase { return true }
        return false
    }

    // MARK: - Input

    /// Feeds wire bytes. Never throws: protocol errors are answered with a
    /// bounded error response and the connection is closed.
    func receive(_ bytes: [UInt8], now: Date = Date()) {
        guard !closed else { return }
        lastInputAt = now
        if !bytes.isEmpty { lastProgressAt = now }
        // A single feed is bounded by the caller (one SPICE message). Body bytes
        // are consumed by the parser below; only unparsed (pipelined) bytes are
        // subject to the input-buffer cap.
        input.append(contentsOf: bytes)
        if case .head = phase, headDeadlineStart == nil, pendingInputBytes > 0 {
            headDeadlineStart = now
        }
        processInput()
        if !closed, pendingInputBytes > limits.maxInputBufferBytes {
            overflowClose()
        }
    }

    private func processInput() {
        while !closed && pendingResponse == nil {
            switch phase {
            case .head:
                guard pendingInputBytes > 0 else { return }
                if headDeadlineStart == nil { headDeadlineStart = lastInputAt ?? Date() }
                let remaining = Array(input[inputStart...])
                do {
                    switch try HTTPRequestParser.parse(remaining, limits: limits) {
                    case .incomplete:
                        return
                    case .complete(let request, let consumed):
                        inputStart += consumed
                        compactInput()
                        headDeadlineStart = nil
                        handleRequestHead(request)
                    }
                } catch {
                    respondParseError(error)
                    return
                }
            case .body(let request, let delivery, let bodyState):
                if !processBody(request: request, delivery: delivery, state: bodyState) {
                    return
                }
            case .responding, .closed:
                return
            }
        }
    }

    private func handleRequestHead(_ request: HTTPRequest) {
        guard let delegate else {
            hardClose()
            return
        }
        switch delegate.httpConnection(self, didBegin: request) {
        case .respond(let response):
            // A declared body was not consumed; closing keeps the framing sane.
            startResponse(response, version: request.version, keepAlive: request.keepAlive,
                          suppressBody: request.isHEAD, forceClose: request.bodyFraming != .none)
        case .reject(let response):
            startResponse(response, version: request.version, keepAlive: request.keepAlive,
                          suppressBody: request.isHEAD, forceClose: true)
        case .receiveBody(let delivery):
            switch request.bodyFraming {
            case .none:
                phase = .body(request, delivery, .identity(remaining: 0))
                finishBody(for: request)
            case .contentLength(let length):
                if case .discard(let limit) = delivery, length > limit {
                    respondError(.payloadTooLarge)
                    return
                }
                phase = .body(request, delivery, .identity(remaining: length))
                queueContinueIfExpected(request)
            case .chunked:
                phase = .body(request, delivery, .chunked(.size, received: 0))
                queueContinueIfExpected(request)
            }
        }
    }

    private func queueContinueIfExpected(_ request: HTTPRequest) {
        guard request.expectsContinue else { return }
        output.append(contentsOf: Self.continueBytes)
    }

    /// Returns `true` if it made progress (caller may call again), `false` when
    /// more input is needed or the connection state changed.
    private func processBody(request: HTTPRequest, delivery: HTTPBodyDelivery, state: BodyState) -> Bool {
        switch state {
        case .identity(let remaining):
            let available = pendingInputBytes
            if remaining == 0 {
                finishBody(for: request)
                return true
            }
            guard available > 0 else { return false }
            let take = min(remaining, available)
            let chunk = input[inputStart ..< inputStart + take]
            if case .forward = delivery {
                switch delegate?.httpConnection(self, didReceiveBodyChunk: chunk) ?? .continue {
                case .continue:
                    break
                case .abort(let response):
                    inputStart += take
                    compactInput()
                    startResponse(response, version: request.version, keepAlive: false,
                                  suppressBody: false, forceClose: true)
                    return false
                }
            }
            inputStart += take
            compactInput()
            if take == remaining {
                phase = .body(request, delivery, .identity(remaining: 0))
                finishBody(for: request)
            } else {
                phase = .body(request, delivery, .identity(remaining: remaining - take))
            }
            return true

        case .chunked(let chunkState, let received):
            return processChunked(request: request, delivery: delivery, state: chunkState, received: received)
        }
    }

    private func processChunked(
        request: HTTPRequest,
        delivery: HTTPBodyDelivery,
        state: ChunkState,
        received: Int
    ) -> Bool {
        switch state {
        case .size:
            guard let lineEnd = findCRLF(from: inputStart) else {
                if pendingInputBytes > limits.maxChunkLineBytes {
                    respondError(.badRequest)
                }
                return false
            }
            let lineLength = lineEnd - inputStart
            guard lineLength <= limits.maxChunkLineBytes else {
                respondError(.badRequest)
                return false
            }
            let line = input[inputStart ..< lineEnd]
            inputStart = lineEnd + 2
            compactInput()
            guard let size = parseChunkSize(line) else {
                respondError(.badRequest)
                return false
            }
            if size == 0 {
                phase = .body(request, delivery, .chunked(.trailers(consumed: 0), received: received))
                return true
            }
            guard received <= limits.maxBodyBytes - size else {
                respondError(.payloadTooLarge)
                return false
            }
            if case .discard(let limit) = delivery, received > limit - size {
                respondError(.payloadTooLarge)
                return false
            }
            phase = .body(request, delivery, .chunked(.data(remaining: size), received: received))
            return true

        case .data(let remaining):
            let available = pendingInputBytes
            if remaining == 0 {
                phase = .body(request, delivery, .chunked(.dataCRLF, received: received))
                return true
            }
            guard available > 0 else { return false }
            let take = min(remaining, available)
            let chunk = input[inputStart ..< inputStart + take]
            if case .forward = delivery {
                switch delegate?.httpConnection(self, didReceiveBodyChunk: chunk) ?? .continue {
                case .continue:
                    break
                case .abort(let response):
                    inputStart += take
                    compactInput()
                    startResponse(response, version: request.version, keepAlive: false,
                                  suppressBody: false, forceClose: true)
                    return false
                }
            }
            inputStart += take
            compactInput()
            let total = received + take
            phase = .body(request, delivery,
                          .chunked(take == remaining ? .dataCRLF : .data(remaining: remaining - take),
                                   received: total))
            return true

        case .dataCRLF:
            guard pendingInputBytes >= 2 else { return false }
            guard input[inputStart] == 0x0D, input[inputStart + 1] == 0x0A else {
                respondError(.badRequest)
                return false
            }
            inputStart += 2
            compactInput()
            phase = .body(request, delivery, .chunked(.size, received: received))
            return true

        case .trailers(let consumed):
            guard let lineEnd = findCRLF(from: inputStart) else {
                if pendingInputBytes > limits.maxTrailerBytes || consumed > limits.maxTrailerBytes {
                    respondError(.badRequest)
                }
                return false
            }
            let lineLength = lineEnd - inputStart
            let total = consumed + lineLength + 2
            guard total <= limits.maxTrailerBytes else {
                respondError(.badRequest)
                return false
            }
            if lineLength == 0 {
                inputStart = lineEnd + 2
                compactInput()
                finishBody(for: request)
                return true
            }
            let line = input[inputStart ..< lineEnd]
            guard Self.isValidTrailerLine(line) else {
                respondError(.badRequest)
                return false
            }
            inputStart = lineEnd + 2
            compactInput()
            phase = .body(request, delivery, .chunked(.trailers(consumed: total), received: received))
            return true
        }
    }

    private func finishBody(for request: HTTPRequest) {
        guard !closed else { return }
        guard let delegate else {
            hardClose()
            return
        }
        if let response = delegate.httpConnection(self, didFinishRequest: request) {
            startResponse(response, version: request.version, keepAlive: request.keepAlive,
                          suppressBody: request.isHEAD, forceClose: false)
        } else {
            hardClose()
        }
    }

    // MARK: - Output

    private func startResponse(
        _ response: HTTPResponse,
        version: HTTPVersion,
        keepAlive: Bool,
        suppressBody: Bool,
        forceClose: Bool
    ) {
        guard !closed, pendingResponse == nil else { return }
        let closeAfter = forceClose || response.closeConnection || !keepAlive
        output.append(contentsOf: response.serializedHead(httpVersion: version, close: closeAfter))
        // In-memory bodies are wrapped in a stream so the output queue stays
        // bounded (a Depth:1 multistatus can exceed the queue by itself).
        let responseBody: HTTPResponseBody
        switch response.body {
        case .bytes(let bytes):
            responseBody = .stream(ByteArrayStream(bytes))
        case .stream:
            responseBody = response.body
        case .empty:
            responseBody = .empty
        }
        var pending = PendingResponse(body: responseBody, bodyDone: false,
                                      closeAfter: closeAfter, suppressBody: suppressBody)
        if suppressBody || !response.status.allowsResponseBody {
            pending.body.closeIfStream()
            pending.bodyDone = true
        } else if case .empty = responseBody {
            pending.bodyDone = true
        }
        pendingResponse = pending
        phase = .responding
        refillResponseBody()
        completeResponseIfDone()
    }

    private func refillResponseBody() {
        guard var pending = pendingResponse, !pending.bodyDone else { return }
        guard case .stream(let stream) = pending.body else {
            pending.bodyDone = true
            pendingResponse = pending
            return
        }
        var emptyReads = 0
        while output.count < Self.maxOutputBufferBytes {
            do {
                guard let chunk = try stream.read(maxBytes: Self.streamReadBytes) else {
                    stream.close()
                    pending.bodyDone = true
                    pendingResponse = pending
                    return
                }
                if chunk.isEmpty {
                    emptyReads += 1
                    if emptyReads > 8 {
                        stream.close()
                        pendingResponse = nil
                        hardClose()
                        return
                    }
                    continue
                }
                emptyReads = 0
                output.append(contentsOf: chunk)
            } catch {
                // A short body must never be presented as success: drop what we
                // have and close the guest connection.
                stream.close()
                pendingResponse = nil
                hardClose()
                return
            }
        }
        pendingResponse = pending
    }

    private func completeResponseIfDone() {
        guard let pending = pendingResponse, pending.bodyDone, output.isEmpty else { return }
        pendingResponse = nil
        if pending.closeAfter {
            markClosed()
        } else {
            phase = .head
            processInput()
        }
    }

    /// Hand the channel at most `totalByteLimit` bytes as ≤64 KiB chunks.
    /// Must be called until it returns no chunks and `isFinished`.
    func drainOutput(maxChunkBytes: Int = HTTPConnection.maxOutputChunkBytes,
                     totalByteLimit: Int = HTTPConnection.maxOutputBufferBytes,
                     now: Date = Date()) -> [[UInt8]] {
        var chunks: [[UInt8]] = []
        var produced = 0
        while !output.isEmpty, produced < totalByteLimit {
            let count = min(output.count, maxChunkBytes, totalByteLimit - produced)
            chunks.append(Array(output[0 ..< count]))
            output.removeFirst(count)
            produced += count
        }
        if !chunks.isEmpty { lastProgressAt = now }
        if let pending = pendingResponse, !pending.bodyDone, output.count < Self.maxOutputBufferBytes {
            refillResponseBody()
            completeResponseIfDone()
        } else {
            completeResponseIfDone()
        }
        if pendingResponse == nil, !closed {
            processInput()
        } else if closed {
            output.removeAll()
        }
        return chunks
    }

    // MARK: - Errors and closing

    private func respondParseError(_ error: HTTPRequestParseError) {
        let status: HTTPStatus
        switch error {
        case .requestLineTooLong: status = .uriTooLong
        case .headTooLarge, .tooManyHeaders, .headerValueTooLarge: status = .requestHeaderFieldsTooLarge
        case .unsupportedVersion: status = .httpVersionNotSupported
        case .invalidExpectation: status = .expectationFailed
        case .contentLengthTooLarge: status = .payloadTooLarge
        case .conflictingFraming, .invalidContentLength, .unsupportedTransferEncoding,
             .malformedRequestLine, .invalidMethod, .invalidTarget, .malformedHeader,
             .obsFold, .duplicateHost, .missingHost:
            status = .badRequest
        }
        respondError(status)
    }

    private func respondError(_ status: HTTPStatus) {
        respondAndClose(HTTPResponse(status: status, closeConnection: true))
    }

    private func overflowClose() {
        if pendingResponse == nil {
            respondAndClose(HTTPResponse(status: .requestHeaderFieldsTooLarge))
        } else {
            hardClose()
        }
    }

    private func respondAndClose(_ response: HTTPResponse) {
        guard !closed else { return }
        discardPendingResponse()
        output.removeAll()
        startResponse(response, version: .http11, keepAlive: false,
                      suppressBody: false, forceClose: true)
        // The response head is queued; drainOutput will emit it and then close.
    }

    /// Engine-initiated timeout: sends `408 Request Timeout` and closes once the
    /// response has drained.
    func enqueueTimeoutResponse() {
        guard !closed else { return }
        respondError(.requestTimeout)
    }

    /// Engine-initiated close (shutdown/revocation/timeout without response).
    func close() {
        guard !closed else { return }
        discardPendingResponse()
        output.removeAll()
        markClosed()
    }

    private func hardClose() {
        guard !closed else { return }
        discardPendingResponse()
        output.removeAll()
        markClosed()
    }

    private func discardPendingResponse() {
        pendingResponse?.body.closeIfStream()
        pendingResponse = nil
    }

    private func markClosed() {
        closed = true
        phase = .closed
        input.removeAll()
        inputStart = 0
        if !closeNotified {
            closeNotified = true
            delegate?.httpConnectionDidClose(self)
        }
    }

    // MARK: - Helpers

    private static let continueBytes = Array("HTTP/1.1 100 Continue\r\n\r\n".utf8)

    private func findCRLF(from start: Int) -> Int? {
        var index = start
        while index + 1 < input.count {
            if input[index] == 0x0D, input[index + 1] == 0x0A { return index }
            index += 1
        }
        return nil
    }

    private func parseChunkSize(_ line: ArraySlice<UInt8>) -> Int? {
        // chunk-size [ chunk-ext ]; extensions are ignored after the first ';'.
        var hex = line
        if let semicolon = hex.firstIndex(of: 0x3B) {
            hex = hex[..<semicolon]
        }
        while let first = hex.first, first == 0x20 || first == 0x09 { hex = hex.dropFirst() }
        while let last = hex.last, last == 0x20 || last == 0x09 { hex = hex.dropLast() }
        guard !hex.isEmpty, hex.count <= 16 else { return nil }
        var value = 0
        for byte in hex {
            let digit: Int
            switch byte {
            case 0x30 ... 0x39: digit = Int(byte - 0x30)
            case 0x41 ... 0x46: digit = Int(byte - 0x41) + 10
            case 0x61 ... 0x66: digit = Int(byte - 0x61) + 10
            default: return nil
            }
            value = value * 16 + digit
            if value > limits.maxBodyBytes { return nil }
        }
        return value
    }

    private static func isValidTrailerLine(_ line: ArraySlice<UInt8>) -> Bool {
        guard let colon = line.firstIndex(of: 0x3A) else { return false }
        let name = String(decoding: line[line.startIndex ..< colon], as: UTF8.self)
        guard HTTPTokens.isValid(name) else { return false }
        let value = String(decoding: line[(colon + 1)...], as: UTF8.self)
        return HTTPHeaderValue.isValidRequestValue(value)
    }

    private func compactInput() {
        if inputStart == input.count {
            input.removeAll(keepingCapacity: true)
            inputStart = 0
        } else if inputStart > 32 * 1024 {
            input.removeFirst(inputStart)
            inputStart = 0
        }
    }
}
