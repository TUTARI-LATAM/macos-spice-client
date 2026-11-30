import Foundation
import Testing
@testable import WebDAV

@Suite("HTTP request parser")
struct HTTPParserTests {
    private func parse(_ text: String) throws -> HTTPRequest {
        switch try HTTPRequestParser.parse(Array(text.utf8)) {
        case .incomplete:
            throw HTTPRequestParseError.malformedRequestLine
        case .complete(let request, _):
            return request
        }
    }

    private func parse(_ text: String, limits: HTTPLimits) throws -> HTTPRequest {
        switch try HTTPRequestParser.parse(Array(text.utf8), limits: limits) {
        case .incomplete:
            throw HTTPRequestParseError.malformedRequestLine
        case .complete(let request, _):
            return request
        }
    }

    @Test func parsesSimpleRequest() throws {
        let request = try parse("GET /hello.txt HTTP/1.1\r\nHost: localhost\r\nUser-Agent: test\r\n\r\n")
        #expect(request.method == .get)
        #expect(request.rawMethod == "GET")
        #expect(request.target == "/hello.txt")
        #expect(request.version == .http11)
        #expect(request.headers.first("Host") == "localhost")
        #expect(request.headers.first("user-agent") == "test")
        #expect(request.bodyFraming == .none)
        #expect(request.keepAlive)
        #expect(!request.expectsContinue)
    }

    @Test func parserReportsConsumedBytesWithBody() throws {
        let bytes = Array("POST /x HTTP/1.1\r\nHost: h\r\nContent-Length: 3\r\n\r\nabcEXTRA".utf8)
        guard case .complete(let request, let consumed) = try HTTPRequestParser.parse(bytes) else {
            Issue.record("expected complete request")
            return
        }
        #expect(request.bodyFraming == .contentLength(3))
        // `consumed` is where the body starts: head + "abc" precede "EXTRA".
        #expect(consumed == bytes.count - "EXTRA".utf8.count - 3)
    }

    @Test func incompleteHeadReturnsIncomplete() throws {
        #expect(try HTTPRequestParser.parse(Array("GET / HTTP/1.1\r\n".utf8)) == .incomplete)
        #expect(try HTTPRequestParser.parse([]) == .incomplete)
    }

    @Test func http10DefaultsToCloseUnlessKeepAlive() throws {
        let closing = try parse("GET / HTTP/1.0\r\n\r\n")
        #expect(!closing.keepAlive)
        let keepAlive = try parse("GET / HTTP/1.0\r\nConnection: keep-alive\r\n\r\n")
        #expect(keepAlive.keepAlive)
    }

    @Test func http11ConnectionClose() throws {
        #expect(!(try parse("GET / HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n")).keepAlive)
    }

    @Test func contentLengthFraming() throws {
        #expect(try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 42\r\n\r\n").bodyFraming == .contentLength(42))
        // Zero-length is normalised to "no body".
        #expect(try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 0\r\n\r\n").bodyFraming == .none)
    }

    @Test func chunkedFraming() throws {
        let request = try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n")
        #expect(request.bodyFraming == .chunked)
    }

    @Test func rejectsAmbiguousFraming() {
        #expect(throws: HTTPRequestParseError.conflictingFraming) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n")
        }
    }

    @Test func rejectsDuplicateContentLengthEvenWhenEqual() {
        #expect(throws: HTTPRequestParseError.invalidContentLength("5,5")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\n")
        }
    }

    @Test func rejectsNonNumericAndNegativeContentLength() {
        #expect(throws: HTTPRequestParseError.invalidContentLength("-1")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: -1\r\n\r\n")
        }
        #expect(throws: HTTPRequestParseError.invalidContentLength("5x")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 5x\r\n\r\n")
        }
        #expect(throws: HTTPRequestParseError.invalidContentLength("+5")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: +5\r\n\r\n")
        }
    }

    @Test func rejectsHugeContentLength() {
        #expect(throws: HTTPRequestParseError.contentLengthTooLarge(Int.max)) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 999999999999999999999\r\n\r\n")
        }
    }

    @Test func rejectsUnsupportedTransferEncoding() {
        #expect(throws: HTTPRequestParseError.unsupportedTransferEncoding("gzip,chunked")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: gzip, chunked\r\n\r\n")
        }
        #expect(throws: HTTPRequestParseError.unsupportedTransferEncoding("chunked,gzip")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked, gzip\r\n\r\n")
        }
    }

    @Test func acceptsChunkedCaseInsensitively() throws {
        #expect(try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: Chunked\r\n\r\n").bodyFraming == .chunked)
    }

    @Test func rejectsTransferEncodingWithNoTokens() {
        // An empty field must not silently select CL/no-body framing (smuggling shape).
        #expect(throws: HTTPRequestParseError.self) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: \r\n\r\n")
        }
    }

    @Test(arguments: [",chunked", "chunked,", "chunked,,gzip", ", "])
    func rejectsTransferEncodingWithEmptyListElements(_ value: String) {
        #expect(throws: HTTPRequestParseError.self) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: \(value)\r\n\r\n")
        }
    }

    @Test func rejectsSplitTransferEncodingHeaders() {
        // Two fields combine into "chunked, chunked", which is not a single chunked coding.
        #expect(throws: HTTPRequestParseError.self) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n")
        }
    }

    @Test func validatesEveryExpectHeader() {
        #expect(throws: HTTPRequestParseError.invalidExpectation("something-else")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nExpect: something-else\r\nContent-Length: 1\r\n\r\n")
        }
    }

    @Test func requiresHostOnHTTP11() {
        #expect(throws: HTTPRequestParseError.missingHost) {
            try parse("GET / HTTP/1.1\r\n\r\n")
        }
    }

    @Test func rejectsDuplicateHost() {
        #expect(throws: HTTPRequestParseError.duplicateHost) {
            try parse("GET / HTTP/1.1\r\nHost: a\r\nHost: b\r\n\r\n")
        }
    }

    @Test func rejectsObsFold() {
        #expect(throws: HTTPRequestParseError.obsFold) {
            try parse("GET / HTTP/1.1\r\nHost: h\r\nX-Test: one\r\n two\r\n\r\n")
        }
    }

    @Test func rejectsBareLF() {
        #expect(throws: HTTPRequestParseError.self) {
            try parse("GET / HTTP/1.1\nHost: h\n\n")
        }
    }

    @Test func rejectsBareCR() {
        #expect(throws: HTTPRequestParseError.self) {
            try parse("GET / HTTP/1.1\r\nHost: h\rX-Test: y\r\n\r\n")
        }
    }

    @Test func rejectsMalformedRequestLine() {
        for line in [
            "GET /\r\n",
            "GET  / HTTP/1.1\r\n",
            " GET / HTTP/1.1\r\n",
            "GET / HTTP/1.1 extra\r\n",
            "GET\t/ HTTP/1.1\r\n",
        ] {
            #expect(throws: HTTPRequestParseError.self, "line: \(line)") {
                try parse(line + "Host: h\r\n\r\n")
            }
        }
    }

    @Test func rejectsInvalidMethod() {
        #expect(throws: HTTPRequestParseError.invalidMethod) {
            try parse("GE/T / HTTP/1.1\r\nHost: h\r\n\r\n")
        }
    }

    @Test func unknownButValidMethodIsParsedAsNil() throws {
        let request = try parse("FROBNICATE / HTTP/1.1\r\nHost: h\r\n\r\n")
        #expect(request.method == nil)
        #expect(request.rawMethod == "FROBNICATE")
    }

    @Test func rejectsInvalidTargets() {
        for target in ["/a b", "/a\u{7F}", "/#frag", ""] {
            #expect(throws: HTTPRequestParseError.self, "target: \(target)") {
                try parse("GET \(target) HTTP/1.1\r\nHost: h\r\n\r\n")
            }
        }
    }

    @Test func acceptsAbsoluteFormTarget() throws {
        let request = try parse("GET http://example.com/a b HTTP/1.1\r\nHost: h\r\n\r\n".replacingOccurrences(of: "a b", with: "a%20b"))
        #expect(request.target == "http://example.com/a%20b")
    }

    @Test func rejectsUnsupportedVersion() {
        #expect(throws: HTTPRequestParseError.unsupportedVersion) {
            try parse("GET / HTTP/2.0\r\nHost: h\r\n\r\n")
        }
    }

    @Test func rejectsHeaderWithoutColon() {
        #expect(throws: HTTPRequestParseError.malformedHeader) {
            try parse("GET / HTTP/1.1\r\nHost: h\r\nNoColonHere\r\n\r\n")
        }
    }

    @Test func rejectsInvalidHeaderName() {
        #expect(throws: HTTPRequestParseError.malformedHeader) {
            try parse("GET / HTTP/1.1\r\nHost: h\r\nBad Name: x\r\n\r\n")
        }
    }

    @Test func rejectsControlCharactersInHeaderValue() {
        #expect(throws: HTTPRequestParseError.malformedHeader) {
            try parse("GET / HTTP/1.1\r\nHost: h\r\nX-Test: a\u{01}b\r\n\r\n")
        }
    }

    @Test func trimsOptionalWhitespaceInHeaderValues() throws {
        let request = try parse("GET / HTTP/1.1\r\nHost: h\r\nX-Test:   spaced  \r\n\r\n")
        #expect(request.headers.first("X-Test") == "spaced")
    }

    @Test func tooManyHeadersRejected() {
        var text = "GET / HTTP/1.1\r\nHost: h\r\n"
        for index in 0 ..< 70 { text += "X-\(index): v\r\n" }
        text += "\r\n"
        #expect(throws: HTTPRequestParseError.tooManyHeaders) { try parse(text) }
    }

    @Test func headerValueTooLargeRejected() {
        let value = String(repeating: "a", count: 9000)
        #expect(throws: HTTPRequestParseError.headerValueTooLarge) {
            try parse("GET / HTTP/1.1\r\nHost: h\r\nX-Big: \(value)\r\n\r\n")
        }
    }

    @Test func requestLineTooLongRejected() {
        let target = "/" + String(repeating: "a", count: 9000)
        #expect(throws: HTTPRequestParseError.requestLineTooLong) {
            try parse("GET \(target) HTTP/1.1\r\nHost: h\r\n\r\n")
        }
    }

    @Test func headTooLargeRejected() {
        var text = "GET / HTTP/1.1\r\nHost: h\r\n"
        // Many small headers under the per-header limit but over the total cap.
        for index in 0 ..< 45 { text += "X-\(index): \(String(repeating: "a", count: 400))\r\n" }
        text += "\r\n"
        #expect(throws: HTTPRequestParseError.headTooLarge) { try parse(text) }
    }

    @Test func limitsAreConfigurable() {
        var limits = HTTPLimits.default
        limits.maxHeaderCount = 2
        #expect(throws: HTTPRequestParseError.tooManyHeaders) {
            try parse("GET / HTTP/1.1\r\nHost: h\r\nA: 1\r\nB: 2\r\n\r\n", limits: limits)
        }
    }

    @Test func expectContinue() throws {
        let request = try parse("PUT /x HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 1\r\n\r\n")
        #expect(request.expectsContinue)
        #expect(throws: HTTPRequestParseError.invalidExpectation("something-else")) {
            try parse("PUT /x HTTP/1.1\r\nHost: h\r\nExpect: something-else\r\nContent-Length: 1\r\n\r\n")
        }
    }

    @Test func nulByteInHeadRejected() {
        var bytes = Array("GET / HTTP/1.1\r\nHost: h\r\nX: ".utf8)
        bytes.append(0)
        bytes.append(contentsOf: Array("\r\n\r\n".utf8))
        #expect(throws: HTTPRequestParseError.self) { try HTTPRequestParser.parse(bytes) }
    }

    @Test func headerCountBoundaryAccepted() throws {
        var text = "GET / HTTP/1.1\r\nHost: h\r\n"
        for index in 0 ..< 60 { text += "X-\(index): v\r\n" }
        text += "\r\n"
        let request = try parse(text)
        #expect(request.headers.allValues("Host") == ["h"])
    }
}
