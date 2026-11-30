import Foundation
import Testing
@testable import WebDAV

@Suite("WebDAV read-only methods")
struct ReadOnlyMethodsTests {
    @Test func optionsAdvertisesDAVClass1AndMethods() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("OPTIONS", "/")
        #expect(response.status == 200)
        #expect(response.headers["dav"] == "1")
        #expect(response.headers["ms-author-via"] == "DAV")
        let allow = response.headers["allow"] ?? ""
        #expect(allow.contains("OPTIONS"))
        #expect(allow.contains("PROPFIND"))
        #expect(allow.contains("GET"))
        #expect(allow.contains("HEAD"))
        #expect(!allow.contains("PUT"))
        #expect(!allow.contains("DELETE"))
        #expect(response.headers["content-length"] == "0")
    }

    @Test func optionsAsterisk() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("OPTIONS", "*")
        #expect(response.status == 200)
        #expect(response.headers["dav"] == "1")
    }

    @Test func propfindDepth0OnRoot() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", "hello")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/", headers: [("Depth", "0")])
        #expect(response.status == 207)
        #expect(response.headers["content-type"]?.contains("application/xml") == true)
        let body = response.bodyText
        #expect(body.contains("<D:multistatus xmlns:D=\"DAV:\">"))
        #expect(body.contains("<D:href>/</D:href>"))
        #expect(body.contains("<D:collection/>"))
        #expect(body.contains("<D:status>HTTP/1.1 200 OK</D:status>"))
        #expect(!body.contains("hello.txt"))
    }

    @Test func propfindDepth1ListsChildrenWithEncodedHrefs() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", "hello")
        try folder.write("sub dir/inside.txt", "inside")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/", headers: [("Depth", "1")])
        #expect(response.status == 207)
        let body = response.bodyText
        #expect(body.contains("<D:href>/hello.txt</D:href>"))
        #expect(body.contains("<D:href>/sub%20dir/</D:href>"))
        #expect(body.contains("<D:getcontentlength>5</D:getcontentlength>"))
        #expect(body.contains("<D:getcontenttype>text/plain; charset=utf-8</D:getcontenttype>"))
    }

    @Test func propfindInfinityIsForbidden() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/", headers: [("Depth", "infinity")])
        #expect(response.status == 403)
        #expect(response.bodyText.contains("propfind-finite-depth"))
    }

    @Test func propfindMissingDepthTreatedAsInfinityRejected() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/")
        #expect(response.status == 403)
    }

    @Test func propfindInvalidDepthRejected() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/", headers: [("Depth", "2")])
        #expect(response.status == 400)
    }

    @Test func propfindMissingResourceIs404() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/missing", headers: [("Depth", "0")])
        #expect(response.status == 404)
    }

    @Test func getServesFileBytes() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", "hello world")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/hello.txt")
        #expect(response.status == 200)
        #expect(response.bodyText == "hello world")
        #expect(response.headers["content-length"] == "11")
        #expect(response.headers["content-type"] == "text/plain; charset=utf-8")
        #expect(response.headers["etag"]?.hasPrefix("\"") == true)
        #expect(response.headers["last-modified"]?.contains("GMT") == true)
        #expect(response.headers["accept-ranges"] == "bytes")
    }

    @Test func getOnDirectoryIs405() async throws {
        let folder = try TempFolder()
        try folder.createDirectory("sub")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/sub")
        #expect(response.status == 405)
        #expect(response.headers["allow"]?.contains("GET") == true)
    }

    @Test func getMissingIs404() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/nope.txt")
        #expect(response.status == 404)
    }

    @Test func headReturnsHeadersButNoBody() async throws {
        let folder = try TempFolder()
        try folder.write("hello.txt", "hello world")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("HEAD", "/hello.txt")
        #expect(response.status == 200)
        #expect(response.body.isEmpty)
        #expect(response.headers["content-length"] == "11")
    }

    @Test func rangeRequestReturns206() async throws {
        let folder = try TempFolder()
        try folder.write("data.bin", "0123456789")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/data.bin", headers: [("Range", "bytes=2-5")])
        #expect(response.status == 206)
        #expect(response.bodyText == "2345")
        #expect(response.headers["content-range"] == "bytes 2-5/10")
        #expect(response.headers["content-length"] == "4")
    }

    @Test func suffixRangeRequest() async throws {
        let folder = try TempFolder()
        try folder.write("data.bin", "0123456789")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/data.bin", headers: [("Range", "bytes=-3")])
        #expect(response.status == 206)
        #expect(response.bodyText == "789")
    }

    @Test func openEndedRangeRequest() async throws {
        let folder = try TempFolder()
        try folder.write("data.bin", "0123456789")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/data.bin", headers: [("Range", "bytes=7-")])
        #expect(response.status == 206)
        #expect(response.bodyText == "789")
    }

    @Test func unsatisfiableRangeIs416() async throws {
        let folder = try TempFolder()
        try folder.write("data.bin", "0123456789")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/data.bin", headers: [("Range", "bytes=10-20")])
        #expect(response.status == 416)
        #expect(response.headers["content-range"] == "bytes */10")
    }

    @Test func malformedRangeIsIgnored() async throws {
        let folder = try TempFolder()
        try folder.write("data.bin", "0123456789")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/data.bin", headers: [("Range", "chickens=1-2")])
        #expect(response.status == 200)
        #expect(response.bodyText == "0123456789")
    }

    @Test func multipleRangesAreIgnored() async throws {
        let folder = try TempFolder()
        try folder.write("data.bin", "0123456789")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/data.bin", headers: [("Range", "bytes=0-1,4-5")])
        #expect(response.status == 200)
        #expect(response.bodyText == "0123456789")
    }

    @Test func readonlyRejectsWrites() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        for (method, path, headers) in [
            ("PUT", "/new.txt", [] as [(String, String)]),
            ("MKCOL", "/newdir", []),
            ("DELETE", "/foo", []),
            ("MOVE", "/foo", [("Destination", "/bar")]),
            ("COPY", "/foo", [("Destination", "/bar")]),
        ] {
            let response = await harness.request(method, path, headers: headers, body: method == "PUT" ? Array("x".utf8) : [])
            #expect(response.status == 403, "\(method) should be rejected read-only (got \(response.status))")
        }
        #expect(!folder.exists("new.txt"))
        #expect(!folder.exists("newdir"))
    }

    @Test func unknownMethodIs405() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("FROBNICATE", "/")
        #expect(response.status == 405)
        #expect(response.headers["allow"] != nil)
    }

    @Test func lockAndUnlockAre405() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let lock = await harness.request("LOCK", "/hello.txt")
        #expect(lock.status == 405)
        let unlock = await harness.request("UNLOCK", "/hello.txt")
        #expect(unlock.status == 405)
    }

    @Test func keepAliveServesTwoRequests() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let core = makeEngine(folder: folder)
        let harness = CoreHarness(core: core)
        // First request keeps the connection open; read its response only.
        let first = await harness.sendRaw("GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(TestHTTPParser.parseResponse(first.data)?.status == 200)
        #expect(!first.ended)
        let second = await harness.sendRaw("GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\n")
        #expect(TestHTTPParser.parseResponse(second.data)?.status == 200)
    }

    @Test func pipelinedRequestsBothAnswered() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let raw = "GET /a.txt HTTP/1.1\r\nHost: x\r\n\r\nGET /a.txt HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n"
        let result = await harness.sendRaw(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.components(separatedBy: "HTTP/1.1 200 OK").count - 1 == 2)
        #expect(result.ended)
    }
}
