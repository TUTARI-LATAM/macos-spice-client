import Foundation
import Testing
@testable import WebDAV

/// Request deadlines that only the engine's periodic sweep can enforce: an open
/// request body or an undrained response has no head deadline and is not "idle".
@Suite("WebDAV request deadlines")
struct RequestDeadlineTests {
    private func readWrite() -> SharedFolderPolicy {
        SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true)
    }

    @Test func stalledPutBodyIsTimedOutAndLeavesNothingBehind() async throws {
        let folder = try TempFolder()
        let clock = TestClock()
        let core = WebDAVServerCore(root: folder.url, policy: readWrite(),
                                    clock: { clock.date })
        let harness = CoreHarness(core: core)
        _ = await harness.sendRaw("PUT /stalled.bin HTTP/1.1\r\nHost: h\r\nContent-Length: 100\r\n\r\nabc")
        // Head and part of the body arrived; the guest then stops. Neither the head
        // deadline nor the keep-alive idle deadline applies to an open body.
        clock.date = clock.date.addingTimeInterval(WebDAVLimit.idleTimeout + 1)
        let outputs = await core.sweepTimeouts()
        let data = outputs.compactMap { output -> Data? in
            if case .bytes(_, let data) = output { return data }
            return nil
        }
        let text = String(decoding: data.flatMap { [UInt8]($0) }, as: UTF8.self)
        #expect(text.contains("HTTP/1.1 408"))
        #expect(outputs.contains { if case .end = $0 { return true } else { return false } })
        #expect(!folder.exists("stalled.bin"))
        #expect(try folder.list().isEmpty, "the aborted PUT temp file must be removed")
        await core.shutdown()
    }

    @Test func stalledGetResponseIsTimedOut() async throws {
        let folder = try TempFolder()
        let payload = [UInt8](repeating: 0x41, count: 600_000)
        try folder.write("big.bin", payload)
        let clock = TestClock()
        let core = WebDAVServerCore(root: folder.url, policy: .readOnly, clock: { clock.date })
        // The engine hands out one batch; the "guest" never drains the rest.
        _ = await core.receive(
            clientID: 1,
            bytes: Array("GET /big.bin HTTP/1.1\r\nHost: h\r\n\r\n".utf8)
        )
        clock.date = clock.date.addingTimeInterval(WebDAVLimit.idleTimeout + 1)
        let outputs = await core.sweepTimeouts()
        #expect(outputs.contains { if case .end = $0 { return true } else { return false } })
        await core.shutdown()
    }
}
