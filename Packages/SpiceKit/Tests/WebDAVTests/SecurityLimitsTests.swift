import Foundation
import Testing
@testable import WebDAV

/// Single-threaded test clock; the engine serializes all access through its actor.
final class TestClock: @unchecked Sendable {
    var date = Date(timeIntervalSince1970: 1_700_000_000)
}

@Suite("WebDAV security and limits")
struct SecurityLimitsTests {
    private func readWrite() -> SharedFolderPolicy {
        SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true)
    }

    @Test func symlinkInsideRootIsNotServed() async throws {
        let folder = try TempFolder()
        try folder.write("outside/secret.txt", "secret")
        let outside = folder.url.appendingPathComponent("outside/secret.txt").path
        try folder.createSymlink("link.txt", to: outside)
        let harness = CoreHarness(core: makeEngine(folder: folder))

        #expect(await harness.request("GET", "/link.txt").status == 403)
        #expect(await harness.request("PROPFIND", "/link.txt", headers: [("Depth", "0")]).status == 403)

        // Directory listing skips the symlink entirely.
        let listing = await harness.request("PROPFIND", "/", headers: [("Depth", "1")])
        #expect(listing.status == 207)
        #expect(!listing.bodyText.contains("link.txt"))
        #expect(listing.bodyText.contains("outside"))
    }

    @Test func symlinkedDirectoryCannotEscapeRoot() async throws {
        let folder = try TempFolder()
        try folder.write("outside/secret.txt", "secret")
        let outsideDirectory = folder.url.appendingPathComponent("outside").path
        try folder.createSymlink("escape", to: outsideDirectory)
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let getStatus = await harness.request("GET", "/escape/secret.txt").status
        #expect(getStatus == 403, "status \(getStatus)")
        let propfindStatus = await harness.request("PROPFIND", "/escape", headers: [("Depth", "1")]).status
        #expect(propfindStatus == 403, "propfind status \(propfindStatus)")
    }

    @Test func deletingSymlinkIsForbidden() async throws {
        let folder = try TempFolder()
        try folder.write("outside/secret.txt", "secret")
        let outside = folder.url.appendingPathComponent("outside/secret.txt").path
        try folder.createSymlink("link.txt", to: outside)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        #expect(await harness.request("DELETE", "/link.txt").status == 403)
        #expect(folder.exists("link.txt"))
    }

    @Test func symlinkedRootIsResolvedToItsDirectory() async throws {
        // The user selects the folder; macOS resolves it. Inside the resolved
        // root, symlink escapes are still blocked.
        let folder = try TempFolder()
        try folder.write("real/file.txt", "ok")
        try folder.write("outside/secret.txt", "secret")
        let link = folder.url.appendingPathComponent("selected")
        try FileManager.default.createSymbolicLink(at: link,
                                                   withDestinationURL: folder.url.appendingPathComponent("real"))
        try folder.createSymlink("real/escape.txt",
                                 to: folder.url.appendingPathComponent("outside/secret.txt").path)
        let harness = CoreHarness(core: WebDAVServerCore(root: link, policy: .readOnly))
        #expect(await harness.request("GET", "/file.txt").status == 200)
        #expect(await harness.request("GET", "/escape.txt").status == 403)
    }

    @Test func unusableRootAnswers503() async throws {
        let folder = try TempFolder()
        let file = try folder.write("not-a-directory", "x")
        let harness = CoreHarness(core: WebDAVServerCore(root: file, policy: .readOnly))
        #expect(await harness.request("OPTIONS", "/").status == 503)
        #expect(await harness.request("GET", "/").status == 503)
    }

    @Test func missingRootAnswers503() async throws {
        let folder = try TempFolder()
        let missing = folder.url.appendingPathComponent("gone")
        let harness = CoreHarness(core: WebDAVServerCore(root: missing, policy: .readOnly))
        #expect(await harness.request("GET", "/").status == 503)
    }

    @Test(arguments: [
        "/../etc/passwd",
        "/%2e%2e/etc/passwd",
        "/..%2fetc%2fpasswd",
        "/a/%2e%2e/%2e%2e",
        "/a%5c..%5cwindows",
        "/a%00b",
        "/a//b",
    ])
    func traversalVectorsAreRejected(_ target: String) async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", target)
        #expect(response.status == 400, "target \(target) returned \(response.status)")
    }

    @Test func backslashPathIsRejected() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        #expect(await harness.request("GET", "/a\\b").status == 400)
    }

    @Test func absoluteFormTraversalIsRejected() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        #expect(await harness.request("GET", "http://localhost/../etc/passwd").status == 400)
        #expect(await harness.request("GET", "http://localhost/ok.txt").status == 404)
    }

    @Test func oversizedDeclaredBodyIsRejectedBeforeReading() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let raw = "PUT /huge HTTP/1.1\r\nHost: h\r\nContent-Length: 2000000000\r\n\r\n"
        let result = await harness.sendRaw(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 413"))
        #expect(!folder.exists("huge"))
    }

    @Test func chunkedUploadOverQuotaIsAbortedAndLeavesNoFile() async throws {
        let folder = try TempFolder()
        let policy = SharedFolderPolicy(allowsGuestWrite: true, maxFileWriteBytes: 5)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let response = await harness.chunkedRequest("PUT", "/big.bin",
                                                     chunks: [[UInt8](repeating: 1, count: 4),
                                                              [UInt8](repeating: 2, count: 4)])
        #expect(response.status == 413)
        #expect(!folder.exists("big.bin"))
        // No temp file either.
        #expect(try folder.list().isEmpty)
    }

    @Test func requestHeaderCapIs431() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        var raw = "GET / HTTP/1.1\r\nHost: h\r\n"
        raw += "X-Big: " + String(repeating: "a", count: 20_000) + "\r\n\r\n"
        let result = await harness.sendRaw(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 431"))
    }

    @Test func requestLineCapIs414() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let raw = "GET /\(String(repeating: "a", count: 10_000)) HTTP/1.1\r\nHost: h\r\n\r\n"
        let result = await harness.sendRaw(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 414"))
    }

    @Test func slowlorisHeadTimesOut() async throws {
        let folder = try TempFolder()
        let clock = TestClock()
        let core = WebDAVServerCore(root: folder.url, policy: .readOnly, clock: { clock.date })
        let harness = CoreHarness(core: core)
        _ = await harness.sendRaw("GET /slow HTTP/1.1\r\nHo")
        clock.date = clock.date.addingTimeInterval(WebDAVLimit.requestHeadTimeout + 1)
        let outputs = await core.sweepTimeouts()
        let data = outputs.compactMap { output -> Data? in
            if case .bytes(_, let data) = output { return data }
            return nil
        }
        let text = String(decoding: data.flatMap { [UInt8]($0) }, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 408"))
        #expect(outputs.contains { if case .end = $0 { return true } else { return false } })
    }

    @Test func idleKeepAliveTimesOut() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let clock = TestClock()
        let core = WebDAVServerCore(root: folder.url, policy: .readOnly, clock: { clock.date })
        let harness = CoreHarness(core: core)
        let first = await harness.sendRaw("GET /a.txt HTTP/1.1\r\nHost: h\r\n\r\n")
        #expect(TestHTTPParser.parseResponse(first.data)?.status == 200)
        clock.date = clock.date.addingTimeInterval(WebDAVLimit.idleTimeout + 1)
        let outputs = await core.sweepTimeouts()
        #expect(outputs == [.end(clientID: 1)])
    }

    @Test func incomingOversizedMessageClosesClient() async throws {
        let folder = try TempFolder()
        let core = makeEngine(folder: folder)
        let outputs = await core.receive(clientID: 1,
                                         bytes: [UInt8](repeating: 0x41,
                                                        count: WebDAVLimit.maxIncomingMessageBytes + 1))
        #expect(outputs == [.end(clientID: 1)])
    }

    @Test func clientCapIsEnforced() async throws {
        let folder = try TempFolder()
        let core = makeEngine(folder: folder)
        for clientID in 1 ... WebDAVLimit.maxClients {
            _ = await core.receive(clientID: Int64(clientID),
                                   bytes: Array("GET / HTTP/1.1\r\n".utf8))
        }
        let rejected = await core.receive(clientID: Int64(WebDAVLimit.maxClients + 1),
                                          bytes: Array("GET / HTTP/1.1\r\nHost: h\r\n\r\n".utf8))
        #expect(rejected == [.end(clientID: Int64(WebDAVLimit.maxClients + 1))])
        await core.shutdown()
    }

    @Test func outputChunksAreAtMost64KiB() async throws {
        let folder = try TempFolder()
        try folder.write("big.bin", [UInt8](repeating: 0x41, count: 600_000))
        let core = makeEngine(folder: folder)
        var outputs = await core.receive(
            clientID: 1,
            bytes: Array("GET /big.bin HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8)
        )
        var ended = false
        while true {
            for output in outputs {
                switch output {
                case .bytes(_, let data):
                    #expect(data.count <= WebDAVLimit.maxOutputChunkBytes)
                case .end:
                    ended = true
                }
            }
            if ended { break }
            outputs = await core.drain(clientID: 1)
            if outputs.isEmpty { break }
        }
        #expect(ended)
    }

    @Test func slowlorisAndOtherClientsAreIndependent() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let core = makeEngine(folder: folder)
        // Client 1 sends a partial head and stalls.
        _ = await core.receive(clientID: 1, bytes: Array("GET /a.txt HTTP/1.1\r\nHo".utf8))
        // Client 2 is served normally.
        let harness = CoreHarness(core: core, clientID: 2)
        let response = await harness.request("GET", "/a.txt")
        #expect(response.status == 200)
        #expect(response.bodyText == "A")
    }

    @Test func propfindEntryCapIsEnforced() async throws {
        let folder = try TempFolder()
        for index in 0 ... WebDAVLimit.maxPropfindEntries {
            try folder.write("file-\(index).txt", "")
        }
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("PROPFIND", "/", headers: [("Depth", "1")])
        #expect(response.status == 507)
    }

    @Test func chunkedUploadSmugglingIsRejected() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nContent-Length: 5\r\nTransfer-Encoding: chunked\r\n\r\n"
        let result = await harness.sendRaw(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 400"))
        #expect(!folder.exists("x"))
    }

    @Test func emptyTransferEncodingIsRejectedBeforeServingTheBody() async throws {
        let folder = try TempFolder()
        try folder.write("secret.txt", "secret")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        // A peer that frames the body as chunked would see the first bytes as a new
        // request; this server must refuse the head instead of guessing.
        let raw = "PUT /x HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: \r\n\r\n"
            + "GET /secret.txt HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n"
        let result = await harness.sendRaw(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 400"))
        #expect(!text.contains("secret"))
        #expect(!folder.exists("x"))
    }

    @Test func rootDeleteIsAlwaysForbidden() async throws {
        let folder = try TempFolder()
        try folder.write("keep.txt", "keep")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        #expect(await harness.request("DELETE", "/").status == 403)
        #expect(await harness.request("DELETE", "/./").status == 400)
        #expect(folder.exists("keep.txt"))
    }

    @Test func shallowRangeOnSymlinkIsForbidden() async throws {
        let folder = try TempFolder()
        try folder.write("outside/secret.txt", "secret")
        let outside = folder.url.appendingPathComponent("outside/secret.txt").path
        try folder.createSymlink("link.txt", to: outside)
        let harness = CoreHarness(core: makeEngine(folder: folder))
        let response = await harness.request("GET", "/link.txt", headers: [("Range", "bytes=0-1")])
        #expect(response.status == 403)
    }
}

