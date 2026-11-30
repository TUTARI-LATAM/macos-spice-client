import Foundation
import Testing
@testable import Proxmox

@Suite("Proxmox preparation API", .serialized)
struct ProxmoxPreparationAPITests {
    private let secret = "5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f"

    private func makeClient() throws -> ProxmoxClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProxmoxTestURLProtocol.self]
        let server = ProxmoxServer(name: "test", host: "pve.example.com", tokenID: "root@pam!spice")
        return try ProxmoxClient(server: server, secret: secret, sessionConfiguration: configuration)
    }

    private func configPath(_ vmid: Int) -> String {
        "/api2/json/nodes/pve-node1/qemu/\(vmid)/config"
    }

    private func statusPath(_ vmid: Int) -> String {
        "/api2/json/nodes/pve-node1/qemu/\(vmid)/status/current"
    }

    private func osInfoPath(_ vmid: Int) -> String {
        "/api2/json/nodes/pve-node1/qemu/\(vmid)/agent/get-osinfo"
    }

    // MARK: updateVMConfig

    @Test func updateVMConfigSendsPUTFormEncodedValuesWithDigest() async throws {
        let path = configPath(701)
        ProxmoxStubRouter.shared.install(.init(status: 200, json: #"{"data":null}"#), forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        try await client.updateVMConfig(
            node: "pve-node1", vmid: 701,
            values: ["spice_enhancements": "videostreaming=all,foldersharing=1", "vga": "qxl",
                     "agent": "1"],
            digest: "abc123")

        let request = try #require(ProxmoxStubRouter.shared.requests(forPath: path).first)
        #expect(request.httpMethod == "PUT")
        #expect(request.url?.path == path)
        #expect(request.value(forHTTPHeaderField: "Authorization")
            == "PVEAPIToken=root@pam!spice=\(secret)")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-www-form-urlencoded")
        let fields = try #require(ProxmoxTestURLProtocol.formFields(of: request))
        #expect(fields["spice_enhancements"] == "videostreaming=all,foldersharing=1")
        #expect(fields["vga"] == "qxl")
        #expect(fields["agent"] == "1")
        #expect(fields["digest"] == "abc123")
    }

    @Test func updateVMConfigWorksWithoutDigestAndAcceptsAnEmptySuccessBody() async throws {
        let path = configPath(702)
        ProxmoxStubRouter.shared.install(.init(status: 200, json: ""), forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        try await client.updateVMConfig(node: "pve-node1", vmid: 702,
                                        values: ["vga": "qxl"], digest: nil)

        let request = try #require(ProxmoxStubRouter.shared.requests(forPath: path).first)
        let fields = try #require(ProxmoxTestURLProtocol.formFields(of: request))
        #expect(fields["vga"] == "qxl")
        #expect(fields["digest"] == nil)
    }

    @Test func updateVMConfigDoesNotSendARequestForAnEmptyPlan() async throws {
        let path = configPath(703)
        ProxmoxStubRouter.shared.install(.init(status: 200, json: #"{"data":null}"#), forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        try await client.updateVMConfig(node: "pve-node1", vmid: 703, values: [:], digest: "abc")
        #expect(ProxmoxStubRouter.shared.requests(forPath: path).isEmpty)
    }

    @Test func updateVMConfigForbiddenExplainsTheMissingPermissions() async throws {
        let path = configPath(704)
        ProxmoxStubRouter.shared.install(
            .init(status: 403, json: #"{"data":null,"message":"Permission check failed (VM.Config.Options)"}"#),
            forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        do {
            try await client.updateVMConfig(node: "pve-node1", vmid: 704,
                                            values: ["spice_enhancements": "foldersharing=1"],
                                            digest: "abc123")
            Issue.record("Expected a forbidden configuration write to throw")
        } catch let error as ProxmoxError {
            #expect(error == .configWriteForbidden("Permission check failed (VM.Config.Options)"))
            let description = try #require(error.errorDescription)
            #expect(description.contains("VM.Config.Options"))
            #expect(description.contains("VM.Config.HWType"))
            #expect(description.contains("VM.PowerMgmt"))
            #expect(description.contains("VM.GuestAgent.Audit"))
        }
    }

    @Test func updateVMConfigKeepsOtherHTTPFailuresTyped() async throws {
        let path = configPath(705)
        ProxmoxStubRouter.shared.install(.init(status: 500, json: #"{"message":"detected modified config file"}"#),
                                        forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        await #expect(throws: ProxmoxError.self) {
            try await client.updateVMConfig(node: "pve-node1", vmid: 705, values: ["vga": "qxl"],
                                            digest: "stale")
        }
    }

    @Test func updateVMConfigRejectsUnsafeNodeNames() async throws {
        let client = try makeClient()
        await #expect(throws: ProxmoxError.self) {
            try await client.updateVMConfig(node: "pve/../evil", vmid: 706, values: ["vga": "qxl"])
        }
    }

    // MARK: vmConfig digest / current

    @Test func vmConfigReadsDigestAndCanRequestCurrentValues() async throws {
        let currentPath = configPath(707)
        ProxmoxStubRouter.shared.install(
            .init(status: 200, json: #"{"data":{"ostype":"l26","agent":"1","vga":"qxl","digest":"deadbeef"}}"#),
            forPath: currentPath)
        defer { ProxmoxStubRouter.shared.remove(currentPath) }
        let client = try makeClient()

        let config = try await client.vmConfig(node: "pve-node1", vmid: 707, current: true)
        #expect(config.digest == "deadbeef")
        #expect(config.folderSharingEnabled == nil)
        let currentRequest = try #require(ProxmoxStubRouter.shared.requests(forPath: currentPath).first)
        #expect(currentRequest.url?.query == "current=1")

        let defaultPath = configPath(708)
        ProxmoxStubRouter.shared.install(
            .init(status: 200, json: #"{"data":{"ostype":"win11","vga":"qxl","digest":"cafe"}}"#),
            forPath: defaultPath)
        defer { ProxmoxStubRouter.shared.remove(defaultPath) }

        let pending = try await client.vmConfig(node: "pve-node1", vmid: 708)
        #expect(pending.digest == "cafe")
        let defaultRequest = try #require(ProxmoxStubRouter.shared.requests(forPath: defaultPath).first)
        #expect(defaultRequest.url?.query == nil)
    }

    // MARK: statusDetail

    @Test func statusDetailParsesStatusUptimeAndQMPState() async throws {
        let path = statusPath(709)
        ProxmoxStubRouter.shared.install(
            .init(status: 200, json: #"{"data":{"status":"running","qmpstatus":"paused","uptime":42}}"#),
            forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        let detail = try await client.statusDetail(node: "pve-node1", vmid: 709)
        #expect(detail.status == "paused")
        #expect(detail.uptime == 42)
        let status = try await client.status(node: "pve-node1", vmid: 709)
        #expect(status == "paused")
    }

    // MARK: guestOSInfo

    @Test func guestOSInfoMapsTheProxmoxResultObject() async throws {
        let path = osInfoPath(710)
        ProxmoxStubRouter.shared.install(.init(status: 200, json: """
        {"data":{"result":{
          "id":"ubuntu",
          "name":"Ubuntu",
          "pretty-name":"Ubuntu 24.04.1 LTS",
          "version":"24.04.1 LTS",
          "kernel-release":"6.8.0-45-generic",
          "machine":"x86_64"
        }}}
        """), forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        let optionalInfo = await client.guestOSInfo(node: "pve-node1", vmid: 710)
        let info = try #require(optionalInfo)
        #expect(info.id == "ubuntu")
        #expect(info.name == "Ubuntu")
        #expect(info.prettyName == "Ubuntu 24.04.1 LTS")
        #expect(info.version == "24.04.1 LTS")
        #expect(info.kernelRelease == "6.8.0-45-generic")
        #expect(info.machine == "x86_64")
        #expect(info.family == .debian)
        #expect(info.displayName == "Ubuntu 24.04.1 LTS")

        let request = try #require(ProxmoxStubRouter.shared.requests(forPath: path).first)
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization")
            == "PVEAPIToken=root@pam!spice=\(secret)")
    }

    @Test func guestOSInfoAcceptsAFlatResultObject() async throws {
        let path = osInfoPath(711)
        ProxmoxStubRouter.shared.install(
            .init(status: 200, json: #"{"data":{"id":"rhel","pretty-name":"Red Hat Enterprise Linux 9.4"}}"#),
            forPath: path)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        let optionalInfo = await client.guestOSInfo(node: "pve-node1", vmid: 711)
        let info = try #require(optionalInfo)
        #expect(info.family == .rhel)
    }

    @Test func guestOSInfoFailsSoftOnForbiddenDisabledAndMalformedResponses() async throws {
        let path = osInfoPath(712)
        defer { ProxmoxStubRouter.shared.remove(path) }
        let client = try makeClient()

        let responses: [ProxmoxStubResponse] = [
            .init(status: 403, json: #"{"message":"Permission check failed (VM.GuestAgent.Audit)"}"#),
            .init(status: 500, json: #"{"message":"QEMU guest agent is not running"}"#),
            .init(status: 200, json: #"{"data":null}"#),
            .init(status: 200, json: #"{"data":{"result":{}}}"#),
            .init(status: 200, json: #"{"data":"unexpected"}"#),
        ]
        for response in responses {
            ProxmoxStubRouter.shared.install(response, forPath: path)
            let info = await client.guestOSInfo(node: "pve-node1", vmid: 712)
            #expect(info == nil, "HTTP \(response.status) must not fail the prep flow")
        }
    }

    @Test func guestOSInfoRejectsUnsafeNodeNamesWithoutThrowing() async throws {
        let client = try makeClient()
        let info = await client.guestOSInfo(node: "pve/../evil", vmid: 713)
        #expect(info == nil)
    }
}
