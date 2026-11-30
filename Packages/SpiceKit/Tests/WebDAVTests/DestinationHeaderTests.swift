import Foundation
import Testing
@testable import WebDAV

/// `Destination` header forms for MOVE/COPY (RFC 4918 §10.3).
@Suite("WebDAV Destination header")
struct DestinationHeaderTests {
    private func readWrite(overwrite: Bool = true) -> SharedFolderPolicy {
        SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: overwrite)
    }

    @Test func moveAcceptsAbsoluteURIDestination() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        // gvfs sends Destination as an absolute URI (RFC 4918 §10.3); the authority
        // is ignored because the server is in-process per SPICE client.
        let response = await harness.request("MOVE", "/a.txt",
                                             headers: [("Destination", "http://localhost:9843/moved.txt")])
        #expect(response.status == 201)
        #expect(try folder.read("moved.txt") == Array("A".utf8))
    }

    @Test func moveRejectsInvalidDestination() async throws {
        let folder = try TempFolder()
        try folder.write("a.txt", "A")
        let harness = CoreHarness(core: makeEngine(folder: folder, policy: readWrite(overwrite: true)))
        let missing = await harness.request("MOVE", "/a.txt")
        #expect(missing.status == 400)
        let traversal = await harness.request("MOVE", "/a.txt",
                                              headers: [("Destination", "/../outside.txt")])
        #expect(traversal.status == 400)
        let encodedSeparator = await harness.request("MOVE", "/a.txt",
                                                     headers: [("Destination", "http://host/a%2Fb")])
        #expect(encodedSeparator.status == 400)
        let otherScheme = await harness.request("MOVE", "/a.txt",
                                                headers: [("Destination", "file:///etc/passwd")])
        #expect(otherScheme.status == 400)
        #expect(folder.exists("a.txt"))
    }
}
