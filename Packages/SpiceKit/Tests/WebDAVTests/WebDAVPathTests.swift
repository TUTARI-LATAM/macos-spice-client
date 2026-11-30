import Foundation
import Testing
@testable import WebDAV

@Suite("WebDAV path policy")
struct WebDAVPathTests {
    @Test func parsesSimpleAndNestedPaths() {
        #expect(WebDAVPath.requestPath(from: "/")?.components == [])
        #expect(WebDAVPath.requestPath(from: "/a/b.txt")?.components == ["a", "b.txt"])
        #expect(WebDAVPath.requestPath(from: "/a/b/")?.trailingSlash == true)
        #expect(WebDAVPath.requestPath(from: "/a/%20b")?.components == ["a", " b"])
        // '+' is a literal plus in a path, not a space.
        #expect(WebDAVPath.requestPath(from: "/a+b")?.components == ["a+b"])
    }

    @Test func stripsQueryString() {
        #expect(WebDAVPath.requestPath(from: "/a/b?x=1&y=2")?.components == ["a", "b"])
    }

    @Test func parsesAbsoluteForm() {
        #expect(WebDAVPath.requestPath(from: "http://example.com/a/b")?.components == ["a", "b"])
        #expect(WebDAVPath.requestPath(from: "https://example.com")?.components == [])
        #expect(WebDAVPath.requestPath(from: "ftp://example.com/a") == nil)
    }

    @Test(arguments: [
        "/../etc/passwd",
        "/a/../../etc/passwd",
        "/a/..",
        "/.",
        "/a/./b",
        "/%2e%2e/etc/passwd",
        "/%2E%2E/%2E%2E",
        "/a/%2e%2e/b",
        "/a%2fb",
        "/..%2f..%2fetc",
        "/a/%5c..%5cwindows",
        "/a\\b",
        "/a//b",
        "//",
        "/a/%00b",
        "/a/%01b",
        "/a/%zz",
        "/a/%2",
        "relative/path",
        "",
    ])
    func rejectsTraversalAndMalformedPaths(_ target: String) {
        #expect(WebDAVPath.requestPath(from: target) == nil, "should reject \(target)")
    }

    @Test func percentDecodingHappensExactlyOnce() throws {
        // "%252e%252e" decodes to the literal string "%2e%2e", which is a legal
        // file name (not traversal) once the filesystem is involved.
        let path = try #require(WebDAVPath.requestPath(from: "/%252e%252e"))
        #expect(path.components == ["%2e%2e"])
        // A second decode would turn it into "..", so this pins single decoding.
        #expect(WebDAVPath.requestPath(from: "/%252e%252e/../x") == nil)
    }

    @Test func preservesUnicodeNames() throws {
        let path = try #require(WebDAVPath.requestPath(from: "/f%C3%BCn%20%E2%9C%93.txt"))
        #expect(path.components == ["fün ✓.txt"])
        #expect(path.href == "/f%C3%BCn%20%E2%9C%93.txt")
    }

    @Test func rejectsOverlongName() {
        let name = String(repeating: "a", count: WebDAVLimit.maxNameBytes + 1)
        #expect(WebDAVPath.requestPath(from: "/\(name)") == nil)
    }

    @Test func acceptsMaximumName() {
        let name = String(repeating: "a", count: WebDAVLimit.maxNameBytes)
        #expect(WebDAVPath.requestPath(from: "/\(name)")?.components.count == 1)
    }

    @Test func rejectsTooDeepPath() {
        let deep = "/" + Array(repeating: "a", count: WebDAVLimit.maxDepth + 1).joined(separator: "/")
        #expect(WebDAVPath.requestPath(from: deep) == nil)
    }

    @Test func rejectsOverlongPath() {
        var path = "/"
        while path.utf8.count < WebDAVLimit.maxPathBytes {
            path += String(repeating: "a", count: 200) + "/"
        }
        #expect(WebDAVPath.requestPath(from: path) == nil)
    }

    @Test func destinationAcceptsOriginFormAndAbsoluteURI() {
        #expect(WebDAVPath.destinationPath(from: "/a/b")?.components == ["a", "b"])
        #expect(WebDAVPath.destinationPath(from: " /a/b ")?.components == ["a", "b"])
        // RFC 4918 §10.3: class-1 clients (gvfs, Windows WebClient) send an absolute
        // URI. The authority is ignored; only the path under the shared root is used.
        #expect(WebDAVPath.destinationPath(from: "http://localhost:9843/a/b")?.components == ["a", "b"])
        #expect(WebDAVPath.destinationPath(from: "https://host/a%20b")?.components == ["a b"])
        // Still rejected: other schemes, traversal and encoded separators.
        #expect(WebDAVPath.destinationPath(from: "file:///a") == nil)
        #expect(WebDAVPath.destinationPath(from: "ftp://host/a") == nil)
        #expect(WebDAVPath.destinationPath(from: "//evil.example/a") == nil)
        #expect(WebDAVPath.destinationPath(from: "a/b") == nil)
        #expect(WebDAVPath.destinationPath(from: "http://host/%2e%2e/x") == nil)
        #expect(WebDAVPath.destinationPath(from: "http://host/a%2Fb") == nil)
    }

    @Test func hrefPercentEncodesSegments() {
        let path = WebDAVPath(components: ["a b", "c#d", "e?f", "ü"], trailingSlash: true)
        #expect(path.href == "/a%20b/c%23d/e%3Ff/%C3%BC/")
        #expect(WebDAVPath(components: [], trailingSlash: true).href == "/")
    }

    @Test func appendingChild() {
        let root = WebDAVPath(components: ["dir"], trailingSlash: true)
        let child = root.appending("file.txt", isDirectory: false)
        #expect(child.components == ["dir", "file.txt"])
        #expect(child.href == "/dir/file.txt")
    }

    @Test func utf8LengthCountsSeparators() {
        #expect(WebDAVPath(components: ["ab", "c"], trailingSlash: false).utf8Length == 5)
        #expect(WebDAVPath(components: [], trailingSlash: true).utf8Length == 0)
    }
}
