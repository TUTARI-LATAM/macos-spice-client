import Testing
@testable import VVFile

/// Security-relevant `.vv` parsing that the existing fixture tests only touch indirectly:
/// the proxy authority parser, `secure-channels` token handling, and how duplicate
/// security keys are resolved. All inputs are synthetic; no real hosts or CA material.
@Suite("VVFile security parsing")
struct VVFileSecurityParsingTests {
    // MARK: - Proxy authority

    /// `http://host:port`, `http://host` (default 3128), bare `host:port`, userinfo and
    /// bracketed IPv6 are the accepted forms (virt-viewer compatible).
    @Test(arguments: [
        ("http://proxy.example:3128", ProxyEndpoint(host: "proxy.example", port: 3128)),
        ("http://proxy.example", ProxyEndpoint(host: "proxy.example", port: 3128)),
        ("HTTP://PROXY.EXAMPLE:8080", ProxyEndpoint(host: "PROXY.EXAMPLE", port: 8080)),
        ("proxy.example:8080", ProxyEndpoint(host: "proxy.example", port: 8080)),
        ("host:65535", ProxyEndpoint(host: "host", port: 65535)),
        ("http://user:pw@proxy.example:81/path", ProxyEndpoint(host: "proxy.example", port: 81)),
        ("http://[2001:db8::1]:3128", ProxyEndpoint(host: "2001:db8::1", port: 3128)),
        ("http://[2001:db8::1]", ProxyEndpoint(host: "2001:db8::1", port: 3128)),
        ("[2001:db8::1]:8080", ProxyEndpoint(host: "2001:db8::1", port: 8080)),
        ("[::1]", ProxyEndpoint(host: "::1", port: 3128)),
        ("http://user@[::1]:8080", ProxyEndpoint(host: "::1", port: 8080)),
    ])
    func validProxyAuthorities(input: String, expected: ProxyEndpoint) {
        #expect(VVFileTesting.parseProxy(input) == expected)
    }

    /// Anything that is not a usable `http` authority is refused (never guessed), because a
    /// half-parsed proxy would silently send the session somewhere the file did not intend.
    @Test(arguments: [
        "",
        "https://proxy.example:3128",
        "socks5://proxy.example:3128",
        "://proxy.example:3128",
        "http://",
        "http:///proxy.example:1",
        "http://proxy.example:",
        "http://proxy.example:0",
        "http://proxy.example:65536",
        "http://proxy.example:abc",
        "http://proxy.example:1?query",
        ":3128",
        "user@:3128",
        "http://[::1",
        "http://[::1]junk",
        "http://[::1]:",
        "http://[::1]:0",
        "http://[::1]:65536",
        "http://[]:3128",
    ])
    func invalidProxyAuthoritiesAreRejected(input: String) {
        #expect(VVFileTesting.parseProxy(input) == nil)
    }

    @Test func parserKeepsABracketedIPv6ProxyAndDropsUserinfo() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\n"
                + "proxy=http://user:secret@[2001:db8::1]:8080/path\n")
        #expect(file.profile.proxy == ProxyEndpoint(host: "2001:db8::1", port: 8080))
        #expect(file.warnings.isEmpty)
    }

    @Test func parserAppliesTheDefaultProxyPort() throws {
        let file = try VVFileParser.parse("[virt-viewer]\ntype=spice\nhost=a\nport=1\nproxy=http://pve.example\n")
        #expect(file.profile.proxy == ProxyEndpoint(host: "pve.example", port: 3128))
    }

    /// An empty `proxy=` means "no proxy", not an error; a present but unusable one rejects
    /// the file instead of falling back to a direct connection.
    @Test func emptyProxyMeansNoProxyButAnUnusableOneIsFatal() throws {
        let empty = try VVFileParser.parse("[virt-viewer]\ntype=spice\nhost=a\nport=1\nproxy=\n")
        #expect(empty.profile.proxy == nil)
        #expect(empty.warnings.isEmpty)

        for value in ["http://pve.example:0", "http://[2001:db8::1", "https://pve.example:3128",
                      "socks5://pve.example:1080", "http://a b:3128"] {
            #expect(throws: VVFileError.invalidValue(key: "proxy")) {
                try VVFileParser.parse("[virt-viewer]\ntype=spice\nhost=a\nport=1\nproxy=\(value)\n")
            }
        }
    }

    // MARK: - secure-channels

    @Test func everyDocumentedChannelNameIsAccepted() throws {
        let names: [ChannelName] = [.main, .display, .inputs, .cursor, .playback, .record,
                                    .smartcard, .usbredir]
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\n"
                + "secure-channels=main;display;inputs;cursor;playback;record;smartcard;usbredir\n")
        #expect(file.profile.secureChannels == .some(Set(names)))
        for name in names {
            #expect(file.profile.secureChannels.requiresTLS(name), "\(name)")
        }
        // This client never opens these, and the file did not ask for them.
        #expect(!file.profile.secureChannels.requiresTLS(.port))
        #expect(!file.profile.secureChannels.requiresTLS(.webdav))
    }

    @Test func tokenNamesAreCaseInsensitiveAndWhitespaceTrimmed() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\nsecure-channels= MAIN ; Inputs \n")
        #expect(file.profile.secureChannels == .some([.main, .inputs]))
    }

    @Test func allWinsRegardlessOfPosition() throws {
        for value in ["all", "display;all", "all;display"] {
            let file = try VVFileParser.parse(
                "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\nsecure-channels=\(value)\n")
            #expect(file.profile.secureChannels == .all, "\(value)")
        }
    }

    @Test func duplicateChannelNamesCollapseToASet() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\nsecure-channels=main;main;display\n")
        #expect(file.profile.secureChannels == .some([.main, .display]))
    }

    /// Fail closed: a token this client does not understand (or an empty value) must reject
    /// the file rather than quietly protect fewer channels than the author asked for.
    @Test(arguments: [
        "secure-channels=",
        "secure-channels=tunnel",
        "secure-channels=all;tunnel",
        "secure-channels=main;tunnel",
        "secure-channels=0",
    ])
    func unknownOrEmptySecureChannelsRejectTheFile(entry: String) {
        #expect(throws: VVFileError.invalidValue(key: "secure-channels")) {
            try VVFileParser.parse(
                "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\n\(entry)\n")
        }
    }

    @Test func secureChannelsWithABomAndCRLFStillParse() throws {
        let text = "\u{FEFF}[virt-viewer]\r\ntype=spice\r\nhost=a\r\nport=1\r\n"
            + "tls-port=2\r\nsecure-channels=all\r\n"
        #expect(try VVFileParser.parse(text).profile.secureChannels == .all)
    }

    // MARK: - Duplicate security keys

    /// GKeyFile semantics: the last value wins and every duplicate is reported as a warning.
    @Test func duplicateCAUsesTheLastValueAndWarns() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\n"
                + "ca=-----BEGIN CERTIFICATE-----\\nfirst\\n-----END CERTIFICATE-----\n"
                + "ca=-----BEGIN CERTIFICATE-----\\nsecond\\n-----END CERTIFICATE-----\n")
        #expect(file.profile.caPEM == "-----BEGIN CERTIFICATE-----\nsecond\n-----END CERTIFICATE-----")
        #expect(file.warnings.contains(.duplicateKey("ca", line: 6)))
    }

    @Test func duplicateHostSubjectUsesTheLastValueAndWarns() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\n"
                + "host-subject=CN=first,O=test\nhost-subject=CN=second,O=test\n")
        #expect(file.profile.hostSubject == "CN=second,O=test")
        #expect(file.warnings.contains(.duplicateKey("host-subject", line: 6)))
    }

    @Test func duplicateSecureChannelsUsesTheLastValueAndWarns() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\n"
                + "secure-channels=main\nsecure-channels=display\n")
        #expect(file.profile.secureChannels == .some([.display]))
        #expect(file.warnings.contains(.duplicateKey("secure-channels", line: 7)))
    }

    /// A duplicate whose last value is unusable still rejects the whole file: last-wins must
    /// not let an earlier (stricter or weaker) value be used as a fallback.
    @Test func duplicateSecureChannelsWithAnInvalidLastValueRejectsTheFile() {
        #expect(throws: VVFileError.invalidValue(key: "secure-channels")) {
            try VVFileParser.parse(
                "[virt-viewer]\ntype=spice\nhost=a\nport=1\ntls-port=2\n"
                    + "secure-channels=all\nsecure-channels=bogus\n")
        }
    }

    /// The session must ask for TLS on exactly the channels the file named. Checked through
    /// the public profile API rather than the password/CA payload.
    @Test func secureChannelSetMapsToPerChannelTLSRequirement() throws {
        let file = try VVFileParser.parse(
            "[virt-viewer]\ntype=spice\nhost=a\nport=5900\ntls-port=61000\n"
                + "secure-channels=main;inputs;usbredir\n")
        #expect(file.profile.secureChannels.requiresTLS(.main))
        #expect(file.profile.secureChannels.requiresTLS(.inputs))
        #expect(file.profile.secureChannels.requiresTLS(.usbredir))
        #expect(!file.profile.secureChannels.requiresTLS(.display))
        #expect(!file.profile.secureChannels.requiresTLS(.cursor))
        #expect(!file.profile.secureChannels.requiresTLS(.playback))
        #expect(!file.profile.secureChannels.requiresTLS(.record))
        #expect(!file.profile.secureChannels.requiresTLS(.smartcard))
    }
}
