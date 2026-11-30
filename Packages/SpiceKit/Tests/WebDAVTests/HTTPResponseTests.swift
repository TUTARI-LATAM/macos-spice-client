import Foundation
import Testing
@testable import WebDAV

@Suite("HTTP response and dates")
struct HTTPResponseTests {
    @Test func statusReasonPhrasesAndBodyRules() {
        #expect(HTTPStatus.ok.rawValue == 200)
        #expect(HTTPStatus.ok.reasonPhrase == "OK")
        #expect(HTTPStatus.multiStatus.rawValue == 207)
        #expect(HTTPStatus.multiStatus.reasonPhrase == "Multi-Status")
        #expect(HTTPStatus.insufficientStorage.rawValue == 507)
        #expect(HTTPStatus.noContent.allowsResponseBody == false)
        #expect(HTTPStatus.multiStatus.allowsResponseBody)
    }

    @Test func serializedResponseHasStandardHeaders() {
        var response = HTTPResponse(status: .ok, body: .bytes([1, 2, 3]))
        response.headers.append(name: "Content-Type", value: "application/octet-stream")
        let head = response.serializedHead(httpVersion: .http11, close: false)
        let text = String(decoding: head, as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("\r\nContent-Type: application/octet-stream\r\n"))
        #expect(text.contains("\r\nContent-Length: 3\r\n"))
        #expect(text.contains("\r\nDate: "))
        #expect(text.contains(" GMT\r\n"))
        #expect(text.hasSuffix("\r\n\r\n"))
        #expect(!text.contains("Connection:"))
    }

    @Test func closeConnectionAddsHeader() {
        let response = HTTPResponse(status: .ok)
        let text = String(decoding: response.serializedHead(httpVersion: .http11, close: true),
                          as: UTF8.self)
        #expect(text.contains("\r\nConnection: close\r\n"))
    }

    @Test func http10KeepAliveAddsHeader() {
        let response = HTTPResponse(status: .ok)
        let text = String(decoding: response.serializedHead(httpVersion: .http10, close: false),
                          as: UTF8.self)
        #expect(text.contains("\r\nConnection: keep-alive\r\n"))
    }

    @Test func noContentHasNoContentLength() {
        let response = HTTPResponse(status: .noContent)
        let text = String(decoding: response.serializedHead(httpVersion: .http11, close: false),
                          as: UTF8.self)
        #expect(!text.lowercased().contains("content-length"))
    }

    @Test func headerValuesCannotInjectCRLF() {
        var response = HTTPResponse(status: .ok)
        response.headers.append(name: "X-Test", value: "value\r\nX-Injected: yes")
        let text = String(decoding: response.serializedHead(httpVersion: .http11, close: false),
                          as: UTF8.self)
        // CR/LF become spaces: no new header line is produced.
        #expect(!text.contains("\r\nX-Injected:"))
        #expect(text.contains("X-Test: value  X-Injected: yes\r\n"))
    }

    @Test func invalidHeaderNamesAreDropped() {
        var response = HTTPResponse(status: .ok)
        response.headers.append(name: "Bad Name", value: "x")
        let text = String(decoding: response.serializedHead(httpVersion: .http11, close: false),
                          as: UTF8.self)
        #expect(!text.contains("Bad Name"))
    }

    @Test func callerContentLengthAndConnectionAreReplaced() {
        var response = HTTPResponse(status: .ok, body: .bytes([1, 2]))
        response.headers.append(name: "Content-Length", value: "999")
        response.headers.append(name: "Connection", value: "keep-alive")
        let text = String(decoding: response.serializedHead(httpVersion: .http11, close: true),
                          as: UTF8.self)
        #expect(text.contains("Content-Length: 2"))
        #expect(!text.contains("Content-Length: 999"))
        #expect(text.contains("Connection: close"))
        #expect(!text.contains("Connection: keep-alive"))
    }

    @Test func dateFormattingIsLocaleIndependentRFC1123() {
        #expect(HTTPDate.rfc1123(Date(timeIntervalSince1970: 0)) == "Thu, 01 Jan 1970 00:00:00 GMT")
        #expect(HTTPDate.rfc1123(Date(timeIntervalSince1970: 784_111_777)) == "Sun, 06 Nov 1994 08:49:37 GMT")
        #expect(HTTPDate.rfc3339(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z")
        #expect(HTTPDate.rfc3339(Date(timeIntervalSince1970: 784_111_777)) == "1994-11-06T08:49:37Z")
    }

    @Test func dateFormattingHandlesFarFutureAndPast() {
        #expect(HTTPDate.rfc1123(Date(timeIntervalSince1970: 4_102_444_800)) == "Fri, 01 Jan 2100 00:00:00 GMT")
        #expect(HTTPDate.rfc1123(Date(timeIntervalSince1970: -1)) == "Wed, 31 Dec 1969 23:59:59 GMT")
    }

    @Test func rangeParserHandlesForms() {
        #expect(HTTPRangeParser.resolve(header: "bytes=0-3", totalSize: 10) == .partial(HTTPRange(offset: 0, length: 4), totalSize: 10))
        #expect(HTTPRangeParser.resolve(header: "bytes=7-", totalSize: 10) == .partial(HTTPRange(offset: 7, length: 3), totalSize: 10))
        #expect(HTTPRangeParser.resolve(header: "bytes=-3", totalSize: 10) == .partial(HTTPRange(offset: 7, length: 3), totalSize: 10))
        #expect(HTTPRangeParser.resolve(header: "bytes=5-100", totalSize: 10) == .partial(HTTPRange(offset: 5, length: 5), totalSize: 10))
        #expect(HTTPRangeParser.resolve(header: "bytes=10-", totalSize: 10) == .unsatisfiable)
        #expect(HTTPRangeParser.resolve(header: "bytes=-0", totalSize: 10) == .full)
        #expect(HTTPRangeParser.resolve(header: "bytes=1-2,4-5", totalSize: 10) == .full)
        #expect(HTTPRangeParser.resolve(header: "items=0-3", totalSize: 10) == .full)
        #expect(HTTPRangeParser.resolve(header: "bytes=abc", totalSize: 10) == .full)
        #expect(HTTPRangeParser.resolve(header: "bytes=5-2", totalSize: 10) == .full)
    }

    @Test func byteArrayStreamChunksAndCloses() throws {
        let stream = ByteArrayStream((0 ..< 100).map { UInt8($0) })
        #expect(stream.contentLength == 100)
        var collected: [UInt8] = []
        while let chunk = stream.read(maxBytes: 30) {
            #expect(chunk.count <= 30)
            collected += chunk
        }
        #expect(collected == (0 ..< 100).map { UInt8($0) })
        stream.close()
        #expect(stream.read(maxBytes: 10) == nil)
    }
}

@Suite("WebDAV property list")
struct PropertyListTests {
    @Test func escapesXMLText() {
        #expect(WebDAVPropertyList.escape("a&b<c>d\"e'f") == "a&amp;b&lt;c&gt;d&quot;e&apos;f")
        #expect(WebDAVPropertyList.escape("plain name.txt") == "plain name.txt")
        #expect(WebDAVPropertyList.escape("emoji \u{1F600}") == "emoji \u{1F600}")
    }

    @Test func multistatusEscapesNamesAndEncodesHrefs() throws {
        let entry = SharedEntry(name: "a&b.txt", isDirectory: false, size: 12,
                                modified: Date(timeIntervalSince1970: 784_111_777),
                                created: Date(timeIntervalSince1970: 784_111_777),
                                etag: "\"etag\"")
        let bytes = WebDAVPropertyList.multistatus(resources: [
            (WebDAVPath(components: ["a&b.txt"], trailingSlash: false), entry),
        ])
        let xml = String(decoding: bytes, as: UTF8.self)
        #expect(xml.hasPrefix("<?xml version=\"1.0\" encoding=\"utf-8\"?>"))
        #expect(xml.contains("<D:multistatus xmlns:D=\"DAV:\">"))
        #expect(xml.contains("<D:href>/a%26b.txt</D:href>"))
        #expect(xml.contains("<D:displayname>a&amp;b.txt</D:displayname>"))
        #expect(xml.contains("<D:getcontentlength>12</D:getcontentlength>"))
        #expect(xml.contains("<D:getetag>&quot;etag&quot;</D:getetag>"))
        #expect(xml.contains("<D:getlastmodified>Sun, 06 Nov 1994 08:49:37 GMT</D:getlastmodified>"))
        #expect(xml.contains("<D:creationdate>1994-11-06T08:49:37Z</D:creationdate>"))
        #expect(xml.contains("<D:resourcetype/>"))
        #expect(xml.hasSuffix("</D:multistatus>\n"))
    }

    @Test func collectionResourceTypeAndHrefTrailingSlash() {
        let entry = SharedEntry(name: "dir", isDirectory: true, size: 0,
                                modified: Date(timeIntervalSince1970: 0),
                                created: Date(timeIntervalSince1970: 0),
                                etag: "\"d\"")
        let xml = String(decoding: WebDAVPropertyList.multistatus(resources: [
            (WebDAVPath(components: ["dir"], trailingSlash: true), entry),
        ]), as: UTF8.self)
        #expect(xml.contains("<D:href>/dir/</D:href>"))
        #expect(xml.contains("<D:resourcetype><D:collection/></D:resourcetype>"))
        #expect(!xml.contains("<D:getcontentlength>"))
    }

    @Test func rootHrefIsSlash() {
        let entry = SharedEntry(name: "", isDirectory: true, size: 0,
                                modified: Date(timeIntervalSince1970: 0),
                                created: Date(timeIntervalSince1970: 0),
                                etag: "\"r\"")
        let xml = String(decoding: WebDAVPropertyList.multistatus(resources: [
            (WebDAVPath(components: [], trailingSlash: true), entry),
        ]), as: UTF8.self)
        #expect(xml.contains("<D:href>/</D:href>"))
        #expect(xml.contains("<D:displayname>/</D:displayname>"))
    }

    @Test func finiteDepthErrorBody() {
        let xml = String(decoding: WebDAVPropertyList.propfindFiniteDepthError(), as: UTF8.self)
        #expect(xml.contains("<D:error xmlns:D=\"DAV:\">"))
        #expect(xml.contains("<D:propfind-finite-depth/>"))
    }

    @Test func contentTypes() {
        #expect(WebDAVContentType.type(for: "a.txt", isDirectory: false) == "text/plain; charset=utf-8")
        #expect(WebDAVContentType.type(for: "a.TXT", isDirectory: false) == "text/plain; charset=utf-8")
        #expect(WebDAVContentType.type(for: "a.unknown", isDirectory: false) == "application/octet-stream")
        #expect(WebDAVContentType.type(for: "noextension", isDirectory: false) == "application/octet-stream")
        #expect(WebDAVContentType.type(for: "dir", isDirectory: true) == "httpd/unix-directory")
    }
}
