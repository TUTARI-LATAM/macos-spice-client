import Foundation
import Synchronization
import Testing
@testable import Proxmox

@Suite("Proxmox VM config")
struct ProxmoxVMConfigTests {
    private func config(_ json: String) throws -> ProxmoxVMConfig {
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8))
        let dictionary = try #require(object as? [String: Any])
        return ProxmoxVMConfig(json: dictionary)
    }

    @Test func decodesOSTypeAgentDisplayAndDiscImages() throws {
        let config = try config("""
        {
          "ostype": "win11",
          "agent": "1",
          "vga": "qxl",
          "ide2": "local:iso/Win11_23H2_English_x64.iso,media=cdrom,size=6G",
          "scsi0": "local-lvm:vm-101-disk-0,size=32G",
          "cores": 4,
          "memory": 8192
        }
        """)
        #expect(config.ostype == "win11")
        #expect(config.guestOS == .windows)
        #expect(config.agentEnabled)
        #expect(config.agentConfig == "1")
        #expect(config.display == .spice)
        #expect(config.vga == "qxl")
        #expect(config.discImages == [
            ProxmoxConfigDiscImage(key: "ide2", volume: "local:iso/Win11_23H2_English_x64.iso",
                                   fileName: "Win11_23H2_English_x64.iso", format: .iso),
        ])
        #expect(config.driveKeys.keys.sorted() == ["ide2", "scsi0"])
        #expect(ProxmoxConfigWarning.warnings(for: config).isEmpty)
    }

    @Test func guestOSMapping() {
        #expect(ProxmoxGuestOS(ostype: "l26") == .linux)
        #expect(ProxmoxGuestOS(ostype: "l24") == .linux)
        #expect(ProxmoxGuestOS(ostype: "win11") == .windows)
        #expect(ProxmoxGuestOS(ostype: "win7") == .windows)
        #expect(ProxmoxGuestOS(ostype: "w2k8") == .windows)
        #expect(ProxmoxGuestOS(ostype: "wvista") == .windows)
        #expect(ProxmoxGuestOS(ostype: "solaris") == .other)
        #expect(ProxmoxGuestOS(ostype: nil) == .unknown)
        #expect(ProxmoxGuestOS(ostype: "") == .unknown)
    }

    @Test func agentValues() {
        #expect(ProxmoxVMConfig.isAgentEnabled("1"))
        #expect(ProxmoxVMConfig.isAgentEnabled("1,fstrim_cloned_disks=1"))
        #expect(ProxmoxVMConfig.isAgentEnabled("enabled=1,freeze-fs=1"))
        #expect(!ProxmoxVMConfig.isAgentEnabled("0"))
        #expect(ProxmoxVMConfig.isAgentEnabled("1,freeze-fs=0"))  // first token wins
        #expect(!ProxmoxVMConfig.isAgentEnabled(nil))
    }

    @Test func displayIsDerivedFromVGAOption() {
        #expect(ProxmoxDisplay(vga: "qxl") == .spice)
        #expect(ProxmoxDisplay(vga: "qxl2") == .spice)
        #expect(ProxmoxDisplay(vga: "qxl,memory=64") == .spice)
        #expect(ProxmoxDisplay(vga: "virtio") == .virtioGPU)
        #expect(ProxmoxDisplay(vga: "std") == .standard)
        #expect(ProxmoxDisplay(vga: nil) == .standard)
        #expect(ProxmoxDisplay(vga: "none") == .none)
        #expect(ProxmoxDisplay(vga: "custom-vga") == .other("custom-vga"))
        #expect(ProxmoxDisplay(vga: "QXL").isSPICE)
    }

    @Test func folderSharingIsParsedFromSpiceEnhancements() throws {
        let enabled = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl", "spice_enhancements": "foldersharing=1"}
        """)
        #expect(enabled.spiceEnhancements == "foldersharing=1")
        #expect(enabled.folderSharingEnabled == true)

        let withOtherSettings = try config("""
        {"ostype": "l26", "spice_enhancements": "videostreaming=all,foldersharing=1"}
        """)
        #expect(withOtherSettings.folderSharingEnabled == true)

        let disabled = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl", "spice_enhancements": "foldersharing=0"}
        """)
        #expect(disabled.folderSharingEnabled == false)

        let otherEnhancementsOnly = try config("""
        {"ostype": "l26", "spice_enhancements": "videostreaming=all"}
        """)
        #expect(otherEnhancementsOnly.folderSharingEnabled == false,
                "A configured Spice Enhancements list without foldersharing defaults it off")

        let absent = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl"}
        """)
        #expect(absent.spiceEnhancements == nil)
        #expect(absent.folderSharingEnabled == nil, "Only an explicit value is reported as a misconfiguration")
    }

    @Test func folderSharingDisabledIsOnlyWarnedWhenExplicitlyConfigured() throws {
        let explicitlyOff = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl", "spice_enhancements": "foldersharing=0"}
        """)
        #expect(ProxmoxConfigWarning.warnings(for: explicitlyOff) == [.folderSharingDisabled])
        let warning = try #require(ProxmoxConfigWarning.warnings(for: explicitlyOff).first)
        #expect(warning.title.contains("Folder sharing"))
        #expect(warning.message.contains("spice_enhancements"))
        #expect(warning.message.contains("spice-webdavd"))

        let enabled = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl", "spice_enhancements": "foldersharing=1"}
        """)
        #expect(ProxmoxConfigWarning.warnings(for: enabled).isEmpty)

        let absent = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl"}
        """)
        #expect(ProxmoxConfigWarning.warnings(for: absent).isEmpty,
                "Most VMs don't enable folder sharing; absence must not produce a warning on every connect")
    }

    @Test func cloudInitAndDisksAreNotReportedAsDiscImages() throws {
        let config = try config("""
        {
          "ostype": "l26",
          "ide0": "local-lvm:vm-100-disk-0,size=32G",
          "ide2": "local-lvm:vm-100-cloudinit,media=cdrom,size=4M",
          "sata0": "local:iso/installer.dmg,media=cdrom",
          "virtio0": "local-lvm:vm-100-disk-1,size=16G"
        }
        """)
        #expect(config.discImages == [
            ProxmoxConfigDiscImage(key: "sata0", volume: "local:iso/installer.dmg",
                                   fileName: "installer.dmg", format: .dmg),
        ])
    }

    @Test func warningsCoverAgentDisplayAndDiscImages() throws {
        let config = try config("""
        {
          "ostype": "win11",
          "agent": "0",
          "vga": "std",
          "ide2": "local:iso/installer.dmg,media=cdrom",
          "sata0": "local:iso/debian-12.5.0-amd64-netinst.iso,media=cdrom"
        }
        """)
        let warnings = ProxmoxConfigWarning.warnings(for: config)
        #expect(warnings.contains(.guestAgentDisabled))
        #expect(warnings.contains(.displayIsNotSPICE(.standard)))
        #expect(warnings.contains(.discImageIsDMG(fileName: "installer.dmg")))
        #expect(warnings.contains(.discImageMayNotMatchGuestOS(guestOS: .windows, fileName: "debian-12.5.0-amd64-netinst.iso")))
        #expect(warnings.count == 4)
        let agent = try #require(warnings.first { $0.id == "agent" })
        #expect(agent.message.contains("optional"))
        #expect(agent.message.contains("spice-vdagent"))
        #expect(agent.message.contains("not required"))
    }

    @Test func warningsPointTheOtherWayForLinuxGuestsAndIgnoreUnrelatedNames() throws {
        let windowsImage = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl",
         "ide2": "local:iso/Win11_23H2_English_x64.iso,media=cdrom"}
        """)
        #expect(ProxmoxConfigWarning.warnings(for: windowsImage) == [
            .discImageMayNotMatchGuestOS(guestOS: .linux, fileName: "Win11_23H2_English_x64.iso"),
        ])

        let neutral = try config("""
        {"ostype": "l26", "agent": "1", "vga": "qxl",
         "ide2": "local:iso/tools-and-drivers.iso,media=cdrom"}
        """)
        #expect(ProxmoxConfigWarning.warnings(for: neutral).isEmpty)
    }

    @Test func unsupportedDiscImageFormatIsWarnedAbout() throws {
        let config = try config("""
        {"ostype": "other", "agent": "1", "vga": "qxl",
         "ide2": "local:iso/disk.raw,media=cdrom"}
        """)
        #expect(ProxmoxConfigWarning.warnings(for: config) == [
            .discImageFormatUnsupported(fileName: "disk.raw"),
        ])
    }
}

@Suite("Proxmox VM config API", .serialized)
struct ProxmoxVMConfigAPITests {
    @Test func vmConfigUsesTheConfigEndpointAndDecodesJSON() async throws {
        let recorded = Mutex<(path: String?, method: String?, authorization: String?)>((nil, nil, nil))
        StubURLProtocol.handler = { request in
            recorded.withLock {
                $0 = (request.url?.path, request.httpMethod,
                      request.value(forHTTPHeaderField: "Authorization"))
            }
            return (200, Data("""
            {"data": {
              "ostype": "win11",
              "agent": "1,fstrim_cloned_disks=1",
              "vga": "qxl2",
              "ide2": "local:iso/Win11.iso,media=cdrom",
              "scsi0": "local-lvm:vm-101-disk-0,size=64G"
            }}
            """.utf8))
        }
        defer { StubURLProtocol.handler = nil }

        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let server = ProxmoxServer(name: "test", host: "pve.example.com", tokenID: "root@pam!spice")
        let client = try ProxmoxClient(server: server, secret: "5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f",
                                       sessionConfiguration: configuration)
        let config = try await client.vmConfig(node: "pve-node1", vmid: 101)

        let request = recorded.withLock { $0 }
        #expect(request.path == "/api2/json/nodes/pve-node1/qemu/101/config")
        #expect(request.method == "GET")
        #expect(request.authorization == "PVEAPIToken=root@pam!spice=5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f")
        #expect(config.ostype == "win11")
        #expect(config.guestOS == .windows)
        #expect(config.agentEnabled)
        #expect(config.display == .spice)
        #expect(config.discImages.first?.fileName == "Win11.iso")
        #expect(config.driveKeys["scsi0"] == "local-lvm:vm-101-disk-0,size=64G")
    }

    @Test func vmConfigRejectsUnsafeNodeNamesAndBadResponses() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let server = ProxmoxServer(name: "test", host: "pve.example.com", tokenID: "root@pam!spice")
        let client = try ProxmoxClient(server: server, secret: "5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f",
                                       sessionConfiguration: configuration)
        await #expect(throws: ProxmoxError.self) {
            try await client.vmConfig(node: "pve/../evil", vmid: 101)
        }

        StubURLProtocol.handler = { _ in (200, Data("[]".utf8)) }
        defer { StubURLProtocol.handler = nil }
        await #expect(throws: ProxmoxError.self) {
            try await client.vmConfig(node: "pve1", vmid: 101)
        }
    }
}

/// URLProtocol stub: answers every request with the handler's status/body.
private final class StubURLProtocol: URLProtocol, @unchecked Sendable {  // stateless apart from the test-serialized handler
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (status, data) = handler(request)
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
