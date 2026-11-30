import Foundation
import Testing
@testable import WebDAV

@Suite("HTTP connection state machine")
struct HTTPConnectionTests {
    /// Delegate that answers from closures and records what it saw.
    final class StubDelegate: HTTPConnectionDelegate {
        var begin: (HTTPRequest) -> HTTPRequestDisposition = { _ in .respond(HTTPResponse(status: .ok)) }
        var chunks: [[UInt8]] = []
        var finish: (HTTPRequest) -> HTTPResponse? = { _ in HTTPResponse(status: .ok) }
        var closed = false
        var didBegin: [HTTPRequest] = []

        func httpConnection(_ connection: HTTPConnection, didBegin request: HTTPRequest) -> HTTPRequestDisposition {
            didBegin.append(request)
            return begin(request)
        }

        func httpConnection(_ connection: HTTPConnection, didReceiveBodyChunk chunk: ArraySlice<UInt8>) -> HTTPBodyChunkDisposition {
            chunks.append(Array(chunk))
            return .continue
        }

        func httpConnection(_ connection: HTTPConnection, didFinishRequest request: HTTPRequest) -> HTTPResponse? {
            finish(request)
        }

        func httpConnectionDidClose(_ connection: HTTPConnection) {
            closed = true
        }
    }

    /// Feeds bytes and drains until the connection has no more output.
    private func drive(
        _ connection: HTTPConnection,
        _ bytes: [UInt8],
        now: Date = Date()
    ) -> [UInt8] {
        connection.receive(bytes, now: now)
        var output: [UInt8] = []
        while true {
            let chunks = connection.drainOutput()
            if chunks.isEmpty { break }
            for chunk in chunks { output.append(contentsOf: chunk) }
        }
        return output
    }

    private func responseText(_ bytes: [UInt8]) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    @Test func servesSimpleGet() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .respond(HTTPResponse(status: .ok, body: .bytes([0x68, 0x69]))) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = drive(connection, Array("GET / HTTP/1.1\r\nHost: h\r\n\r\n".utf8))
        let text = responseText(output)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.hasSuffix("\r\n\r\nhi"))
        #expect(delegate.didBegin.count == 1)
    }

    @Test func splitFeedsByteByByte() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .respond(HTTPResponse(status: .ok, body: .bytes([0x68, 0x69]))) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        var output: [UInt8] = []
        for byte in Array("GET / HTTP/1.1\r\nHost: h\r\n\r\n".utf8) {
            output += drive(connection, [byte])
        }
        #expect(responseText(output).hasSuffix("\r\n\r\nhi"))
        #expect(delegate.didBegin.count == 1)
    }

    @Test func keepAliveHandlesSequentialRequests() {
        let delegate = StubDelegate()
        delegate.begin = { request in
            .respond(HTTPResponse(status: .ok, body: .bytes(Array(request.target.utf8))))
        }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let first = responseText(drive(connection, Array("GET /one HTTP/1.1\r\nHost: h\r\n\r\n".utf8)))
        #expect(first.hasSuffix("/one"))
        let second = responseText(drive(connection, Array("GET /two HTTP/1.1\r\nHost: h\r\n\r\n".utf8)))
        #expect(second.hasSuffix("/two"))
        #expect(!connection.isClosed)
    }

    @Test func pipelinedRequestsAnsweredInOrder() {
        let delegate = StubDelegate()
        delegate.begin = { request in
            .respond(HTTPResponse(status: .ok, body: .bytes(Array(request.target.utf8))))
        }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = responseText(drive(
            connection,
            Array("GET /one HTTP/1.1\r\nHost: h\r\n\r\nGET /two HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8)
        ))
        #expect(output.contains("/one"))
        #expect(output.contains("/two"))
        #expect(output.range(of: "/one")!.lowerBound < output.range(of: "/two")!.lowerBound)
        #expect(connection.isFinished)
    }

    @Test func connectionCloseEndsAfterResponse() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .respond(HTTPResponse(status: .ok)) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        _ = drive(connection, Array("GET / HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8))
        #expect(connection.isFinished)
        #expect(delegate.closed)
    }

    @Test func expectContinueIsFlushedBeforeBody() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        delegate.finish = { _ in HTTPResponse(status: .created) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = responseText(drive(
            connection,
            Array("PUT /x HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello".utf8)
        ))
        let continueRange = output.range(of: "HTTP/1.1 100 Continue\r\n\r\n")
        let createdRange = output.range(of: "HTTP/1.1 201 Created")
        #expect(continueRange != nil)
        #expect(createdRange != nil)
        #expect(continueRange!.lowerBound < createdRange!.lowerBound)
        #expect(Array(delegate.chunks.joined()) == Array("hello".utf8))
    }

    @Test func identityBodyIsForwarded() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        delegate.finish = { _ in HTTPResponse(status: .created) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let body = (0 ..< 3000).map { UInt8(truncatingIfNeeded: $0) }
        var raw = Array("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        raw += body
        let output = responseText(drive(connection, raw))
        #expect(output.hasPrefix("HTTP/1.1 201 Created"))
        #expect(delegate.chunks.reduce(0) { $0 + $1.count } == body.count)
        #expect(Array(delegate.chunks.joined()) == body)
    }

    @Test func chunkedBodyIsDechunked() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        delegate.finish = { _ in HTTPResponse(status: .created) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            + "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 201 Created"))
        #expect(Array(delegate.chunks.joined()) == Array("hello world".utf8))
    }

    @Test func chunkedBodyWithTrailerIsAccepted() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        delegate.finish = { _ in HTTPResponse(status: .created) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            + "1\r\nZ\r\n0\r\nX-Trailer: yes\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 201 Created"))
        #expect(Array(delegate.chunks.joined()) == Array("Z".utf8))
    }

    @Test func chunkExtensionsAreIgnored() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        delegate.finish = { _ in HTTPResponse(status: .created) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            + "5;name=value;flag\r\nhello\r\n0\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 201 Created"))
        #expect(Array(delegate.chunks.joined()) == Array("hello".utf8))
    }

    @Test func chunkSizeOverflowIsRejectedWithoutTrapping() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
            + "FFFFFFFFFFFFFFFF\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 400 Bad Request"))
        #expect(connection.isFinished)
    }

    @Test func hostileTrailerLineIs400() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        var raw = Array("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n".utf8)
        raw += Array("1\r\nZ\r\n0\r\n".utf8)
        raw += Array("Bad Trailer: v\r\n".utf8)  // space in the field name
        raw += Array("\r\n".utf8)
        let output = responseText(drive(connection, Array(raw)))
        #expect(output.hasPrefix("HTTP/1.1 400 Bad Request"))
    }

    @Test func emptyTransferEncodingCannotSmuggleAPipelinedRequest() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        delegate.finish = { _ in HTTPResponse(status: .created) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: \r\n\r\n"
            + "GET /smuggled HTTP/1.1\r\nHost: h\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 400 Bad Request"))
        #expect(delegate.didBegin.isEmpty, "the body bytes must not be parsed as a request")
    }

    @Test func randomInputStaysBoundedAndNeverCrashes() {
        var state: UInt64 = 0x5EED_1234_ABCD_0001
        func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        for iteration in 0 ..< 200 {
            let delegate = StubDelegate()
            delegate.begin = { _ in .receiveBody(.forward) }
            delegate.finish = { _ in HTTPResponse(status: .ok) }
            let connection = HTTPConnection(clientID: Int64(iteration), limits: .default, delegate: delegate)
            let byteCount = Int(next() % 4096)
            var bytes: [UInt8] = []
            for _ in 0 ..< byteCount {
                // Bias towards CR/LF/colon/hex/space so more structural paths are hit.
                switch next() % 8 {
                case 0: bytes.append(0x0D)
                case 1: bytes.append(0x0A)
                case 2: bytes.append(0x3A)
                case 3: bytes.append(0x20)
                case 4: bytes.append(0x30 + UInt8(next() % 10))
                default: bytes.append(UInt8(truncatingIfNeeded: next() % 26) + 0x41)
                }
            }
            connection.receive(bytes)
            _ = connection.drainOutput()
            #expect(connection.pendingInputBytes <= HTTPLimits.default.maxInputBufferBytes
                || connection.isClosed)
            #expect(connection.pendingOutputBytes <= HTTPConnection.maxOutputBufferBytes
                + HTTPConnection.streamReadBytes * 2)
        }
    }

    @Test func malformedChunkedBodyIs400() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.forward) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\nZZZ\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 400 Bad Request"))
        #expect(connection.isFinished)
    }

    @Test func malformedRequestHeadIs400AndCloses() {
        let delegate = StubDelegate()
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = responseText(drive(connection, Array("GET / HTTP/1.1\r\nHost h\r\n\r\n".utf8)))
        #expect(output.hasPrefix("HTTP/1.1 400 Bad Request"))
        #expect(connection.isFinished)
    }

    @Test func oversizedContentLengthIs413() {
        var limits = HTTPLimits.default
        limits.maxBodyBytes = 1000
        let delegate = StubDelegate()
        let connection = HTTPConnection(clientID: 1, limits: limits, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 5000\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 413 Payload Too Large"))
        #expect(connection.isFinished)
    }

    @Test func discardLimitRejectsLargeIgnoredBody() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .receiveBody(.discard(limit: 10)) }
        delegate.finish = { _ in HTTPResponse(status: .ok) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PROPFIND / HTTP/1.1\r\nHost: h\r\nContent-Length: 100\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 413 Payload Too Large"))
    }

    @Test func chunkedSmugglingIsRejected() {
        let delegate = StubDelegate()
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n"
        let output = responseText(drive(connection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 400 Bad Request"))
        #expect(connection.isFinished)
    }

    @Test func headResponseSuppressesBodyButKeepsContentLength() {
        let delegate = StubDelegate()
        delegate.begin = { _ in
            .respond(HTTPResponse(status: .ok, body: .bytes(Array(repeating: 0x41, count: 10))))
        }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = responseText(drive(connection, Array("HEAD /x HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8)))
        #expect(output.contains("Content-Length: 10"))
        #expect(output.hasSuffix("\r\n\r\n"))
        #expect(!output.contains("AAAAAAAAAA"))
    }

    @Test func streamedResponseIsChunkedByTheConnection() {
        let body = [UInt8](repeating: 0x41, count: 200_000)
        let delegate = StubDelegate()
        delegate.begin = { _ in
            .respond(HTTPResponse(status: .ok, body: .stream(ByteArrayStream(body))))
        }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = drive(connection, Array("GET /big HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8))
        let text = responseText(output)
        #expect(text.hasPrefix("HTTP/1.1 200 OK"))
        #expect(output.count == text.utf8.count)
        let headerEnd = output.firstRange(of: [0x0D, 0x0A, 0x0D, 0x0A])
        let bodyBytes = Array(output[(headerEnd!.upperBound)...])
        #expect(bodyBytes == body)
    }

    @Test func partialHeadThenTimeoutHook() {
        let delegate = StubDelegate()
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        _ = drive(connection, Array("GET /slow HTTP/1.1\r\nHo".utf8))
        #expect(connection.headDeadlineStart != nil)
        connection.enqueueTimeoutResponse()
        let output = responseText(drive(connection, []))
        #expect(output.hasPrefix("HTTP/1.1 408 Request Timeout"))
        #expect(connection.isFinished)
    }

    @Test func abortWhileReadingBodySendsResponseAndCloses() {
        final class AbortingDelegate: HTTPConnectionDelegate {
            func httpConnection(_ connection: HTTPConnection, didBegin request: HTTPRequest) -> HTTPRequestDisposition {
                .receiveBody(.forward)
            }

            func httpConnection(_ connection: HTTPConnection, didReceiveBodyChunk chunk: ArraySlice<UInt8>) -> HTTPBodyChunkDisposition {
                .abort(HTTPResponse(status: .insufficientStorage, closeConnection: true))
            }

            func httpConnection(_ connection: HTTPConnection, didFinishRequest request: HTTPRequest) -> HTTPResponse? {
                HTTPResponse(status: .ok)
            }

            func httpConnectionDidClose(_ connection: HTTPConnection) {}
        }
        let aborting = AbortingDelegate()
        let abortConnection = HTTPConnection(clientID: 2, limits: .default, delegate: aborting)
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 100\r\n\r\nabc"
        let output = responseText(drive(abortConnection, Array(raw.utf8)))
        #expect(output.hasPrefix("HTTP/1.1 507 Insufficient Storage"))
        #expect(abortConnection.isFinished)
    }

    @Test func inputBufferIsBounded() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .respond(HTTPResponse(status: .ok)) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        // A request head plus a large pipelined flood while no response can be
        // drained: the connection must close instead of buffering it all.
        var raw = Array("GET / HTTP/1.1\r\nHost: h\r\n\r\n".utf8)
        raw += [UInt8](repeating: 0x41, count: 200_000)
        connection.receive(raw)
        #expect(connection.isClosed)
    }

    @Test func zeroLengthResponseStillCloses() {
        let delegate = StubDelegate()
        delegate.begin = { _ in .respond(HTTPResponse(status: .noContent)) }
        let connection = HTTPConnection(clientID: 1, limits: .default, delegate: delegate)
        let output = responseText(drive(connection, Array("DELETE /x HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8)))
        #expect(output.hasPrefix("HTTP/1.1 204 No Content"))
        #expect(connection.isFinished)
    }
}

private extension Array where Element == UInt8 {
    func firstRange(of pattern: [UInt8]) -> Range<Int>? {
        guard !pattern.isEmpty, count >= pattern.count else { return nil }
        for start in 0 ... (count - pattern.count) where Array(self[start ..< start + pattern.count]) == pattern {
            return start ..< start + pattern.count
        }
        return nil
    }
}
