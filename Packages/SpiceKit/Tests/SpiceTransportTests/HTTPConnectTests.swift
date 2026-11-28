import Testing
@testable import SpiceTransport

/// Focused tests for the pure HTTP CONNECT helpers used by the `.vv` `proxy=` tunnel
/// (audit finding 8). A `CONNECT` target is written verbatim into the request line, so the
/// allow-list and the response parser are hostile-input boundaries: they must be exact,
/// fail closed, and tolerate a response split across real TCP reads.
@Suite("HTTP CONNECT tunnel")
struct HTTPConnectTests {
    // MARK: - Request line

    @Test func requestIsAWellFormedConnectWithMatchingHostHeader() throws {
        let bytes = try #require(HTTPConnect.request(target: "pve.example:61000"))
        #expect(String(decoding: bytes, as: UTF8.self)
                == "CONNECT pve.example:61000 HTTP/1.1\r\nHost: pve.example:61000\r\n\r\n")
        // Header and request end on the same blank line, and the request has no body.
        #expect(HTTPConnect.headerEnd(in: bytes) == bytes.count)
    }

    @Test(arguments: [
        "proxy.example",
        "proxy.example:3128",
        "10.0.0.1:5900",
        "[2001:db8::1]:61000",
        "[fe80::1%25en0]:5900",  // IPv6 zone id, percent-encoded as in a URL
        "pvespiceproxy:6527b3e1:101:pve1::abc123:61000",
        "host_name.example",
        "host~name",
        "host-._:1",
    ])
    func safeTargetsAreAccepted(target: String) throws {
        #expect(HTTPConnect.isSafeTarget(target))
        let request = try #require(HTTPConnect.request(target: target))
        #expect(String(decoding: request, as: UTF8.self)
                == "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n")
    }

    /// Every character the allow-list is documented to accept; `%` covers an encoded IPv6
    /// zone and `:` the Proxmox opaque token.
    @Test(arguments: ["a", "z", "A", "Z", "0", "9", "-", ".", "_", "~", ":", "[", "]", "%"])
    func everyDocumentedTargetCharacterIsAllowed(character: String) {
        #expect(HTTPConnect.isSafeTarget(character))
    }

    /// Whitespace, control characters and URL/HTTP delimiters would end the request line or
    /// inject another header, so they must be refused before a request is built.
    @Test(arguments: [
        "",
        " ",
        "\t",
        "host name",
        "host\tname",
        "host\r",
        "host\n",
        "host\r\nX-Evil: 1",
        "host/1",
        "host?x",
        "host#fragment",
        "user@host",
        "host\\x",
        "host\"x",
        "host'x",
        "host;x",
        "host=x",
        "host&x",
        "host,x",
        "host\u{0}",
        "hôte.example",
        "host。example",
        "host\u{7F}",
    ])
    func unsafeTargetsAreRejected(target: String) {
        #expect(!HTTPConnect.isSafeTarget(target))
        #expect(HTTPConnect.request(target: target) == nil)
    }

    @Test func targetLengthLimitIsOneKiBOfUTF8() {
        let maximum = String(repeating: "a", count: 1024)
        #expect(HTTPConnect.isSafeTarget(maximum))
        #expect(HTTPConnect.request(target: maximum) != nil)

        let tooLong = String(repeating: "a", count: 1025)
        #expect(!HTTPConnect.isSafeTarget(tooLong))
        #expect(HTTPConnect.request(target: tooLong) == nil)
    }

    // MARK: - Header terminator

    @Test func headerEndReturnsTheIndexJustPastTheTerminator() {
        #expect(HTTPConnect.headerEnd(in: []) == nil)
        #expect(HTTPConnect.headerEnd(in: [0x0D, 0x0A, 0x0D]) == nil)
        #expect(HTTPConnect.headerEnd(in: [0x0D, 0x0A, 0x0D, 0x0A]) == 4)
        #expect(HTTPConnect.headerEnd(in: [0x41, 0x0D, 0x0A, 0x0D, 0x0A]) == 5)
        #expect(HTTPConnect.headerEnd(in: [0x41, 0x0D, 0x0A, 0x0D, 0x0A, 0x42]) == 5)
    }

    @Test func headerEndRequiresTheFullCRLFCRLF() {
        // LF-only (or a missing final CR) is not a valid HTTP header terminator; refusing it
        // is fail-closed: the framer reports a protocol error instead of guessing.
        #expect(HTTPConnect.headerEnd(in: Array("HTTP/1.1 200 OK\nX: y\n\n".utf8)) == nil)
        #expect(HTTPConnect.headerEnd(in: Array("HTTP/1.1 200 OK\r\nX: y\r\n\r".utf8)) == nil)
        #expect(HTTPConnect.headerEnd(in: Array("HTTP/1.1 200 OK\r\nX: y\n\r\n".utf8)) == nil)
    }

    /// The framer accumulates bytes one at a time (`handleInput`); the helper must not
    /// report a terminator until its last byte has arrived, and must leave body bytes alone.
    @Test func headerEndOnlyCompletesOnTheFinalByteOfTheTerminator() throws {
        let header = Array("HTTP/1.1 200 OK\r\nProxy-Agent: pve-test\r\n\r\n".utf8)
        let response = header + Array("TLS ClientHello".utf8)
        let expected = response.count - "TLS ClientHello".utf8.count
        #expect(expected == header.count)

        for length in 0..<expected {
            #expect(HTTPConnect.headerEnd(in: Array(response.prefix(length))) == nil,
                    "incomplete header of \(length) bytes must not parse")
        }
        let complete = try #require(HTTPConnect.headerEnd(in: Array(response.prefix(expected))))
        #expect(complete == expected)
        #expect(HTTPConnect.headerEnd(in: response) == expected)
    }

    @Test func oversizedHeaderWithoutTerminatorIsReportedIncomplete() {
        // 16 KiB is already over the framer's cap; the helper must stay linear and not
        // report a header, while a terminator on the last bytes is still found.
        let huge = [UInt8](repeating: 0x41, count: 16 * 1024)
        #expect(HTTPConnect.headerEnd(in: huge) == nil)
        let terminated = huge + [0x0D, 0x0A, 0x0D, 0x0A]
        #expect(HTTPConnect.headerEnd(in: terminated) == terminated.count)
    }

    // MARK: - Status line

    @Test(arguments: [
        ("HTTP/1.1 200 OK\r\n", 200),
        ("HTTP/1.0 403 Forbidden\r\n", 403),
        ("HTTP/1.1 407 Proxy Authentication Required\r\n", 407),
        ("HTTP/1.1 200\r\n", 200),  // no reason phrase
        ("HTTP/1.1 204 No Content\r\nX-Proxy: pve\r\n\r\n", 204),
        ("HTTP/1.0 302 Found\r\nLocation: elsewhere\r\n\r\n", 302),
    ])
    func statusCodeParsesCommonProxyResponses(text: String, expected: Int) {
        #expect(HTTPConnect.statusCode(ofResponse: Array(text.utf8)) == expected)
    }

    @Test func statusCodeIgnoresTheReasonPhraseContent() {
        #expect(HTTPConnect.statusCode(
            ofResponse: Array("HTTP/1.1 407 Autenticación requerida\r\n".utf8)) == 407)

        // An untrusted proxy can send arbitrary bytes in the reason; only the numeric code
        // matters, and invalid UTF-8 must not crash the parser.
        var bytes = Array("HTTP/1.1 502 ".utf8)
        bytes += [0xFF, 0xFE]
        bytes += [0x0D, 0x0A]
        #expect(HTTPConnect.statusCode(ofResponse: bytes) == 502)
    }

    @Test(arguments: [
        "",
        "HTTP/1.1",
        "HTTP/1.1\r\n",
        "HTTP/1.1 200",  // no CR: the status line is not complete yet
        "HTTP/1.1 200OK\r\n",
        "HTTP/1.1 abc\r\n",
        "HTTP/2 200 OK\r\n",
        "HTTP/1 200 OK\r\n",
        "hTTP/1.1 200 OK\r\n",
        "ICY 200 OK\r\n",
        "SIP/2.0 200 OK\r\n",
        "HTTP/1.1\t200\r\n",
        "\r\nHTTP/1.1 200 OK\r\n",
    ])
    func malformedStatusLinesAreRejected(text: String) {
        #expect(HTTPConnect.statusCode(ofResponse: Array(text.utf8)) == nil)
    }

    @Test func headerEndAndStatusCodeAgreeOnAProxyResponse() throws {
        let response = Array("HTTP/1.1 403 Forbidden\r\nProxy-Agent: pve-test\r\n\r\n".utf8)
            + Array("refused".utf8)
        let end = try #require(HTTPConnect.headerEnd(in: response))
        #expect(HTTPConnect.statusCode(ofResponse: Array(response.prefix(end))) == 403)
    }
}
