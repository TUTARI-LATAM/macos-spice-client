import Foundation
import Testing
@testable import WebDAV

@Suite("WebDAV write methods")
struct WriteMethodsTests {
    private func readWrite(overwrite: Bool = false, entries: Int = WebDAVLimit.maxEntries) -> SharedFolderPolicy {
        SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: overwrite, maxEntries: entries)
    }

    @Test func putCreatesFile() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("PUT", "/new.txt", body: Array("hello guest".utf8))
        #expect(response.status == 201)
        #expect(try folder.read("new.txt") == Array("hello guest".utf8))
        #expect(response.headers["etag"] != nil)
        #expect(response.headers["last-modified"] != nil)
        // No temp files left behind.
        #expect(try folder.list() == ["new.txt"])
    }

    @Test func putWithConnectionClose() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("PUT", "/a.bin", body: Array(repeating: 0x42, count: 1000))
        #expect(response.status == 201)
        #expect(try folder.read("a.bin") == [UInt8](repeating: 0x42, count: 1000))
    }

    @Test func putEmptyBodyCreatesEmptyFile() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("PUT", "/empty.txt")
        #expect(response.status == 201)
        #expect(try folder.read("empty.txt").isEmpty)
    }

    @Test func putChunkedBody() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.chunkedRequest("PUT", "/chunked.txt",
                                                     chunks: [Array("hello ".utf8), Array("world".utf8)])
        #expect(response.status == 201)
        #expect(try folder.read("chunked.txt") == Array("hello world".utf8))
    }

    @Test func putToExistingFileRequiresOverwritePolicy() async throws {
        let folder = try TempFolder()
        try folder.write("existing.txt", "original")
        let noOverwrite = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: false)))
        let rejected = await noOverwrite.request("PUT", "/existing.txt", body: Array("changed".utf8))
        #expect(rejected.status == 403)
        #expect(try folder.read("existing.txt") == Array("original".utf8))

        let overwrite = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let accepted = await overwrite.request("PUT", "/existing.txt", body: Array("changed".utf8))
        #expect(accepted.status == 204)
        #expect(try folder.read("existing.txt") == Array("changed".utf8))
        #expect(try folder.list() == ["existing.txt"])
    }

    @Test func putToMissingParentIs409() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("PUT", "/no/such/dir/file.txt", body: Array("x".utf8))
        #expect(response.status == 409)
    }

    @Test func putToRootIsForbidden() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("PUT", "/", body: Array("x".utf8))
        #expect(response.status == 403)
    }

    @Test func putToDirectoryIsConflict() async throws {
        let folder = try TempFolder()
        try folder.createDirectory("dir")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("PUT", "/dir", body: Array("x".utf8))
        #expect(response.status == 409)
    }

    @Test func putHonoursIfNoneMatchStar() async throws {
        let folder = try TempFolder()
        try folder.write("exists.txt", "x")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let conflict = await harness.request("PUT", "/exists.txt",
                                             headers: [("If-None-Match", "*")],
                                             body: Array("y".utf8))
        #expect(conflict.status == 412)
        let created = await harness.request("PUT", "/fresh.txt",
                                            headers: [("If-None-Match", "*")],
                                            body: Array("y".utf8))
        #expect(created.status == 201)
    }

    @Test func putHonoursIfMatch() async throws {
        let folder = try TempFolder()
        try folder.write("file.txt", "one")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let head = await harness.request("HEAD", "/file.txt")
        let etag = try #require(head.headers["etag"])
        let mismatch = await harness.request("PUT", "/file.txt",
                                             headers: [("If-Match", "\"bogus\"")],
                                             body: Array("two".utf8))
        #expect(mismatch.status == 412)
        let matching = await harness.request("PUT", "/file.txt",
                                             headers: [("If-Match", etag)],
                                             body: Array("two".utf8))
        #expect(matching.status == 204)
        #expect(try folder.read("file.txt") == Array("two".utf8))
    }

    @Test func putEnforcesPerFileLimit() async throws {
        let folder = try TempFolder()
        let policy = SharedFolderPolicy(allowsGuestWrite: true, maxFileWriteBytes: 5)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let response = await harness.request("PUT", "/big.bin", body: [UInt8](repeating: 1, count: 10))
        #expect(response.status == 413)
        #expect(!folder.exists("big.bin"))
    }

    @Test func putEnforcesSessionWriteQuota() async throws {
        let folder = try TempFolder()
        let policy = SharedFolderPolicy(allowsGuestWrite: true, maxFileWriteBytes: 100,
                                        maxSessionWriteBytes: 10)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let first = await harness.request("PUT", "/a.bin", body: [UInt8](repeating: 1, count: 8))
        #expect(first.status == 201)
        let second = await harness.request("PUT", "/b.bin", body: [UInt8](repeating: 1, count: 8))
        #expect(second.status == 507)
        #expect(!folder.exists("b.bin"))
    }

    @Test func putEnforcesEntryQuota() async throws {
        let folder = try TempFolder()
        let policy = SharedFolderPolicy(allowsGuestWrite: true, maxEntries: 1)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let first = await harness.request("PUT", "/a.txt", body: Array("a".utf8))
        #expect(first.status == 201)
        let second = await harness.request("PUT", "/b.txt", body: Array("b".utf8))
        #expect(second.status == 507)
    }

    @Test func putExpectContinueGetsInterimResponse() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        var raw = Array("PUT /expect.txt HTTP/1.1\r\nHost: h\r\nExpect: 100-continue\r\nContent-Length: 5\r\nConnection: close\r\n\r\n".utf8)
        raw += Array("hello".utf8)
        let result = await harness.exchange(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 100 Continue"))
        #expect(text.contains("HTTP/1.1 201 Created"))
        #expect(text.range(of: "100 Continue")!.lowerBound < text.range(of: "201 Created")!.lowerBound)
        #expect(try folder.read("expect.txt") == Array("hello".utf8))
    }

    @Test func mkcolCreatesCollection() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("MKCOL", "/newdir")
        #expect(response.status == 201)
        #expect(folder.exists("newdir"))
    }

    @Test func mkcolExistingIs405() async throws {
        let folder = try TempFolder()
        try folder.createDirectory("dir")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("MKCOL", "/dir")
        #expect(response.status == 405)
    }

    @Test func mkcolMissingParentIs409() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("MKCOL", "/a/b")
        #expect(response.status == 409)
    }

    @Test func mkcolWithBodyDefersCreation() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("MKCOL", "/withbody", body: Array("<xml/>".utf8))
        #expect(response.status == 201)
        #expect(folder.exists("withbody"))
    }

    @Test func mkcolWithMalformedChunkedBodyCreatesNothing() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        var raw = Array("MKCOL /broken HTTP/1.1\r\nHost: h\r\nTransfer-Encoding: chunked\r\n\r\n".utf8)
        raw += Array("ZZ\r\n".utf8)
        let result = await harness.exchange(raw)
        let text = String(decoding: result.data, as: UTF8.self)
        #expect(text.contains("400 Bad Request"))
        #expect(!folder.exists("broken"))
    }

    @Test func moveRenamesFile() async throws {
        let folder = try TempFolder()
        try folder.write("from.txt", "content")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("MOVE", "/from.txt", headers: [("Destination", "/to.txt")])
        #expect(response.status == 201)
        #expect(!folder.exists("from.txt"))
        #expect(try folder.read("to.txt") == Array("content".utf8))
    }

    @Test func moveOverwriteSemantics() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        try folder.write("b.txt", "B")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let refused = await harness.request("MOVE", "/a.txt",
                                            headers: [("Destination", "/b.txt"), ("Overwrite", "F")])
        #expect(refused.status == 412)
        let replaced = await harness.request("MOVE", "/a.txt",
                                             headers: [("Destination", "/b.txt"), ("Overwrite", "T")])
        #expect(replaced.status == 204)
        #expect(try folder.read("b.txt") == Array("A".utf8))
    }

    @Test func moveRootIsForbidden() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("MOVE", "/", headers: [("Destination", "/x")])
        #expect(response.status == 403)
    }

    @Test func moveIntoOwnDescendantIs409() async throws {
        let folder = try TempFolder()
        try folder.createDirectory("a/inner")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("MOVE", "/a", headers: [("Destination", "/a/inner/a")])
        #expect(response.status == 409)
    }

    @Test func copyFile() async throws {
        let folder = try TempFolder()
        try folder.write("source.txt", "copy me")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/source.txt", headers: [("Destination", "/dest.txt")])
        #expect(response.status == 201)
        #expect(try folder.read("dest.txt") == Array("copy me".utf8))
        #expect(try folder.read("source.txt") == Array("copy me".utf8))
    }

    @Test func copyDirectoryDepthZero() async throws {
        let folder = try TempFolder()
        try folder.write("src/child.txt", "child")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/src",
                                             headers: [("Destination", "/dst"), ("Depth", "0")])
        #expect(response.status == 201)
        #expect(folder.exists("dst"))
        #expect(!folder.exists("dst/child.txt"))
    }

    @Test func copyDirectoryDepthOne() async throws {
        let folder = try TempFolder()
        try folder.write("src/child.txt", "child")
        try folder.write("src/nested/deep.txt", "deep")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/src",
                                             headers: [("Destination", "/dst"), ("Depth", "1")])
        #expect(response.status == 201)
        #expect(try folder.read("dst/child.txt") == Array("child".utf8))
        #expect(folder.exists("dst/nested"))
        #expect(!folder.exists("dst/nested/deep.txt"))
    }

    @Test func copyDirectoryInfinity() async throws {
        let folder = try TempFolder()
        try folder.write("src/child.txt", "child")
        try folder.write("src/nested/deep.txt", "deep")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/src",
                                             headers: [("Destination", "/dst"), ("Depth", "infinity")])
        #expect(response.status == 201)
        #expect(try folder.read("dst/child.txt") == Array("child".utf8))
        #expect(try folder.read("dst/nested/deep.txt") == Array("deep".utf8))
    }

    @Test func copyInvalidDepthIs400() async throws {
        let folder = try TempFolder()
        try folder.write("src.txt", "x")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/src.txt",
                                             headers: [("Destination", "/dst.txt"), ("Depth", "2")])
        #expect(response.status == 400)
    }

    @Test func copyOverwritePolicy() async throws {
        let folder = try TempFolder()
        try folder.write("src.txt", "new")
        try folder.write("dst.txt", "old")
        let noOverwrite = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: false)))
        let refused = await noOverwrite.request("COPY", "/src.txt", headers: [("Destination", "/dst.txt")])
        #expect(refused.status == 403)

        let overwrite = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let accepted = await overwrite.request("COPY", "/src.txt", headers: [("Destination", "/dst.txt")])
        #expect(accepted.status == 204)
        #expect(try folder.read("dst.txt") == Array("new".utf8))
    }

    @Test func copySkipsSymlinksInsideSource() async throws {
        let folder = try TempFolder()
        try folder.write("outside/secret.txt", "secret")
        let outside = folder.url.appendingPathComponent("outside/secret.txt").path
        try folder.createDirectory("src")
        try folder.createSymlink("src/link.txt", to: outside)
        try folder.write("src/real.txt", "real")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/src", headers: [("Destination", "/dst")])
        #expect(response.status == 201)
        #expect(try folder.read("dst/real.txt") == Array("real".utf8))
        #expect(!folder.exists("dst/link.txt"))
    }

    @Test func copyIntoOwnDescendantIs409() async throws {
        let folder = try TempFolder()
        try folder.createDirectory("a/inner")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/a", headers: [("Destination", "/a/inner/a")])
        #expect(response.status == 409)
    }

    @Test func deleteFileAndDirectory() async throws {
        let folder = try TempFolder()
        try folder.write("file.txt", "x")
        try folder.write("dir/child/inside.txt", "y")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let file = await harness.request("DELETE", "/file.txt")
        #expect(file.status == 204)
        #expect(!folder.exists("file.txt"))
        let directory = await harness.request("DELETE", "/dir")
        #expect(directory.status == 204)
        #expect(!folder.exists("dir"))
    }

    @Test func deleteMissingIs404AndRootIsForbidden() async throws {
        let folder = try TempFolder()
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        #expect(await harness.request("DELETE", "/missing").status == 404)
        #expect(await harness.request("DELETE", "/").status == 403)
    }

    @Test func deleteIsBoundedByEntryPolicy() async throws {
        let folder = try TempFolder()
        for index in 0 ..< 5 { try folder.write("dir/file\(index).txt", "x") }
        let policy = SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true, maxEntries: 2)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let response = await harness.request("DELETE", "/dir")
        #expect(response.status == 507)
        #expect(folder.exists("dir"))
    }

    @Test func policyCanBeTightenedAtRuntime() async throws {
        let folder = try TempFolder()
        let core = makeEngine(folder: folder, policy: readWrite())
        let harness = CoreHarness(core: core)
        #expect(await harness.request("PUT", "/one.txt", body: Array("1".utf8)).status == 201)
        await core.updatePolicy(.readOnly)
        #expect(await harness.request("PUT", "/two.txt", body: Array("2".utf8)).status == 403)
        #expect(!folder.exists("two.txt"))
    }

    @Test func moveTrailingSlashDirectory() async throws {
        let folder = try TempFolder()
        try folder.write("dir/file.txt", "x")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("MOVE", "/dir/", headers: [("Destination", "/moved/")])
        #expect(response.status == 201)
        #expect(try folder.read("moved/file.txt") == Array("x".utf8))
    }

    // MARK: - Source/destination relation (RFC 4918 §9.8.5, §9.9.2)

    @Test func copyOntoItselfIsForbiddenAndKeepsTheData() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "original")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/a.txt", headers: [("Destination", "/a.txt")])
        #expect(response.status == 403)
        #expect(try folder.read("a.txt") == Array("original".utf8))
    }

    @Test func copyDirectoryOntoItselfIsForbiddenAndKeepsTheTree() async throws {
        let folder = try TempFolder()
        try folder.write("dir/keep.txt", "keep")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("COPY", "/dir", headers: [("Destination", "/dir")])
        #expect(response.status == 403)
        #expect(try folder.read("dir/keep.txt") == Array("keep".utf8))
    }

    @Test func copyChildOntoItsAncestorIsRejectedAndKeepsTheTree() async throws {
        let folder = try TempFolder()
        try folder.write("dir/keep.txt", "keep")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        // Replacing the destination collection would delete the source with it.
        let response = await harness.request("COPY", "/dir/keep.txt", headers: [("Destination", "/dir")])
        #expect(response.status == 409, "status \(response.status)")
        #expect(try folder.read("dir/keep.txt") == Array("keep".utf8))
    }

    @Test func moveOntoItselfIsForbidden() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "data")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let response = await harness.request("MOVE", "/a.txt", headers: [("Destination", "/a.txt")])
        #expect(response.status == 403)
        #expect(try folder.read("a.txt") == Array("data".utf8))
    }

    /// APFS is normally case-insensitive: `/Dir` and `/dir` are one directory even
    /// though the component check cannot see it. Skipped on a case-sensitive volume.
    @Test func copyOntoSameResourceThroughCaseAliasIsForbidden() async throws {
        let folder = try TempFolder()
        try folder.write("Dir/keep.txt", "keep")
        let alias = folder.url.appendingPathComponent("dir")
        guard FileManager.default.fileExists(atPath: alias.path) else { return }
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let same = await harness.request("COPY", "/Dir", headers: [("Destination", "/dir")])
        #expect(same.status == 403, "status \(same.status)")
        let descendant = await harness.request("COPY", "/Dir",
                                               headers: [("Destination", "/dir/sub")])
        #expect(descendant.status == 409, "status \(descendant.status)")
        #expect(try folder.read("Dir/keep.txt") == Array("keep".utf8))
        #expect(!folder.exists("Dir/sub"))
    }

    @Test func copyOverBudgetFileKeepsTheDestination() async throws {
        let folder = try TempFolder()
        try folder.write("dst.txt", "old")
        try folder.write("src.txt", "0123456789")
        let policy = SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true,
                                        maxFileWriteBytes: 5)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let response = await harness.request("COPY", "/src.txt",
                                             headers: [("Destination", "/dst.txt")])
        #expect(response.status == 413, "status \(response.status)")
        // The destination must not be deleted just because the source is too big.
        #expect(try folder.read("dst.txt") == Array("old".utf8))
        #expect(try folder.read("src.txt") == Array("0123456789".utf8))
    }

    @Test func copyOverBudgetDirectoryKeepsTheDestination() async throws {
        let folder = try TempFolder()
        try folder.write("dst/keep.txt", "keep")
        for index in 0 ..< 3 { try folder.write("src/file\(index).txt", "x") }
        let policy = SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true, maxEntries: 2)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: policy))
        let response = await harness.request("COPY", "/src", headers: [("Destination", "/dst")])
        #expect(response.status == 507, "status \(response.status)")
        // Nothing was copied or deleted: the whole tree is rejected before mutating.
        #expect(try folder.read("dst/keep.txt") == Array("keep".utf8))
        #expect(!folder.exists("dst/file0.txt"))
    }

    @Test func putMaximumLengthNameIsCreatedAtomically() async throws {
        let folder = try TempFolder()
        let name = String(repeating: "n", count: WebDAVLimit.maxNameBytes)
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite()))
        let response = await harness.request("PUT", "/\(name)", body: Array("x".utf8))
        #expect(response.status == 201)
        #expect(try folder.read(name) == Array("x".utf8))
        #expect(try folder.list() == [name], "the hidden temp name must not leak")
    }
}
