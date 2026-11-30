import Foundation
import Testing
@testable import WebDAV

@Suite("WebDAV server core")
struct WebDAVServerCoreTests {
    @Test func endIsEmittedExactlyOnce() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let core = makeEngine(folder: folder)
        var outputs = await core.receive(
            clientID: 5,
            bytes: Array("GET /a.txt HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8)
        )
        while true {
            if outputs.contains(where: { if case .end = $0 { return true } else { return false } }) {
                break
            }
            let more = await core.drain(clientID: 5)
            #expect(!more.isEmpty)
            outputs = more
        }
        let ends = outputs.filter { if case .end = $0 { return true } else { return false } }
        #expect(ends.count == 1)
        // The client state is gone: a new connection can be created for the id.
        let next = await core.receive(clientID: 5,
                                      bytes: Array("GET /a.txt HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8))
        #expect(next.contains { if case .bytes = $0 { return true } else { return false } })
        await core.shutdown()
    }

    @Test func drainReturnsEmptyWhenNothingPending() async throws {
        let folder = try TempFolder()
        let core = makeEngine(folder: folder)
        #expect(await core.drain(clientID: 1).isEmpty)
        await core.shutdown()
    }

    @Test func closeClientDropsState() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let core = makeEngine(folder: folder)
        _ = await core.receive(clientID: 1, bytes: Array("GET /a.txt HTTP/1.1\r\nHost: h\r\n\r\n".utf8))
        await core.closeClient(1)
        // Reusing the client id starts a fresh connection rather than resuming.
        let response = await CoreHarness(core: core).request("GET", "/a.txt")
        #expect(response.status == 200)
        await core.shutdown()
    }

    @Test func shutdownStopsServing() async throws {
        let folder = try TempFolder()
        let core = makeEngine(folder: folder)
        _ = await core.receive(clientID: 1, bytes: Array("GET / HTTP/1.1\r\nHost: h\r\n\r\n".utf8))
        await core.shutdown()
        #expect(await core.receive(clientID: 1, bytes: []) == [.end(clientID: 1)])
        #expect(await core.sweepTimeouts().isEmpty)
    }

    @Test func updatePolicyAffectsReadOnlyToWrite() async throws {
        let folder = try TempFolder()
        let core = makeEngine(folder: folder)
        let harness = CoreHarness(core: core)
        #expect(await harness.request("PUT", "/a.txt", body: Array("a".utf8)).status == 403)
        await core.updatePolicy(SharedFolderPolicy(allowsGuestWrite: true))
        #expect(await harness.request("PUT", "/a.txt", body: Array("a".utf8)).status == 201)
        #expect(try folder.read("a.txt") == Array("a".utf8))
        await core.shutdown()
    }

    @Test func separateClientsHaveSeparateConnections() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let core = makeEngine(folder: folder)
        let first = CoreHarness(core: core, clientID: 1)
        let second = CoreHarness(core: core, clientID: 2)
        async let one = first.request("GET", "/a.txt")
        async let two = second.request("GET", "/a.txt")
        let (a, b) = await (one, two)
        #expect(a.status == 200)
        #expect(b.status == 200)
        #expect(a.bodyText == "A")
        #expect(b.bodyText == "A")
        await core.shutdown()
    }

    @Test func largeGetIsStreamedAcrossDrainCalls() async throws {
        let folder = try TempFolder()
        let payload = (0 ..< 700_000).map { UInt8(truncatingIfNeeded: $0) }
        try folder.write("big.bin", payload)
        let core = makeEngine(folder: folder)
        var outputs = await core.receive(
            clientID: 1,
            bytes: Array("GET /big.bin HTTP/1.1\r\nHost: h\r\nConnection: close\r\n\r\n".utf8)
        )
        var body: [UInt8] = []
        var ended = false
        var batches = 0
        while true {
            batches += 1
            for output in outputs {
                switch output {
                case .bytes(_, let data):
                    body.append(contentsOf: data)
                case .end:
                    ended = true
                }
            }
            if ended { break }
            outputs = await core.drain(clientID: 1)
            if outputs.isEmpty { break }
        }
        #expect(ended)
        #expect(batches > 1)
        let headerEnd = TestHTTPParser.findHeaderEnd(body)
        #expect(headerEnd != nil)
        let headers = String(decoding: body[0 ..< headerEnd!], as: UTF8.self)
        #expect(headers.contains("Content-Length: \(payload.count)"))
        let responseBody = Array(body[(headerEnd! + 4)...])
        #expect(responseBody == payload)
        await core.shutdown()
    }

    @Test func propfindOutputLargerThanOneBatchStreams() async throws {
        let folder = try TempFolder()
        for index in 0 ..< 400 {
            try folder.write("file-\(index)-with-a-long-name.txt", "")
        }
        let core = makeEngine(folder: folder)
        let harness = CoreHarness(core: core)
        let response = await harness.request("PROPFIND", "/", headers: [("Depth", "1")])
        #expect(response.status == 207)
        #expect(response.body.count > 100_000)
        #expect(response.bodyText.contains("file-399-with-a-long-name.txt"))
        await core.shutdown()
    }

    @Test func invalidRootDoesNotCrashOnAllMethods() async throws {
        let folder = try TempFolder()
        let file = try folder.write("file", "x")
        let core = WebDAVServerCore(root: file, policy: .readWrite)
        let harness = CoreHarness(core: core)
        for method in ["OPTIONS", "PROPFIND", "GET", "HEAD", "PUT", "MKCOL", "DELETE", "MOVE", "COPY", "LOCK"] {
            let response = await harness.request(method, "/x")
            #expect(response.status == 503, "\(method) got \(response.status)")
        }
        await core.shutdown()
    }
}
