import AppKit
import Carbon.HIToolbox
import Foundation
import SpiceKit
import Testing
import VNC
@testable import SpiceClient

/// Hosted tests for the native VNC console UI layer: connection lifecycle, window-key
/// clipboard gating, echo suppression, ordered input and the Mac→RFB key mapping. No VNC
/// server or network is involved; the session and pasteboard are injected fakes.
@MainActor
struct VNCConsoleTests {
    // MARK: - Connection lifecycle

    @Test func connectsAndReportsTheGuestConsole() async throws {
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings())

        model.start()
        #expect(await waitUntil { model.phase == .connected })
        #expect(connector.openCount == 1)
        #expect(session.started)
        #expect(connector.openRequests == [true]) // General shareClipboard default is on

        model.stop()
        #expect(await waitUntil { session.closed })
    }

    @Test func reconnectOpensAFreshSessionInTheSameWindow() async throws {
        let connector = FakeVNCConnector()
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings())
        model.start()
        #expect(await waitUntil { model.phase == .connected })
        let first = try #require(connector.sessions.first)

        model.reconnect()
        #expect(await waitUntil { connector.openCount == 2 })
        #expect(await waitUntil { model.phase == .connected })
        #expect(await waitUntil { first.closed })
        #expect(connector.sessions.count == 2)
        model.stop()
    }

    @Test func sessionEndShowsTheReasonAndAllowsReconnect() async throws {
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings())
        model.start()
        #expect(await waitUntil { model.phase == .connected })

        session.yield(.disconnected("The VNC server closed the connection."))
        #expect(await waitUntil { model.phase == .ended("The VNC server closed the connection.") })
        #expect(await waitUntil { session.closed })
        model.stop()
    }

    @Test func aConnectionFailureIsShownAsAUserFacingMessage() async throws {
        let connector = FakeVNCConnector()
        connector.openError = VNCConsoleTestError.authentication
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings())

        model.start()
        #expect(await waitUntil {
            if case let .ended(message) = model.phase {
                return message?.contains("authentication failed") == true
            }
            return false
        })
        model.stop()
    }

    @Test func inputKeepsTheOrderTheUserProducedIt() async throws {
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings())
        model.start()
        #expect(await waitUntil { model.phase == .connected })

        model.sendPointer(x: 10, y: 20, buttonMask: 1)
        model.sendKey(keysym: 0x63, down: true)
        model.sendKey(keysym: 0x63, down: false)
        model.sendMacKey(code: UInt16(kVK_ANSI_V), characters: "v", down: true)

        #expect(await waitUntil { session.log.count == 4 })
        #expect(session.log == [
            "pointer 10,20 1",
            "key 0x63 down",
            "key 0x63 up",
            "macKey 9 down",
        ])
        model.stop()
    }

    // MARK: - Clipboard gating and echo suppression

    @Test func clipboardEventsDoNotTouchABackgroundPasteboard() async throws {
        let pasteboard = FakeVNCPasteboard()
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings(),
                                    pasteboard: pasteboard)
        model.start()
        #expect(await waitUntil { model.phase == .connected })
        #expect(!model.isWindowKey)
        var bells = 0
        model.onBell = { bells += 1 }

        session.yield(.clipboardText("background"))
        session.yield(.clipboardText("background"))
        session.yield(.bell) // FIFO sentinel: both clipboard events were handled first
        #expect(await waitUntil { bells == 1 })
        #expect(pasteboard.text == nil)

        model.isWindowKey = true
        session.yield(.clipboardText("foreground"))
        #expect(await waitUntil { pasteboard.text == "foreground" })
        #expect(model.clipboardState == .received(bytes: 10))
        model.stop()
    }

    @Test func turningSharingOffStopsReadingThePasteboard() async throws {
        let pasteboard = FakeVNCPasteboard()
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings(),
                                    pasteboard: pasteboard)
        model.start()
        #expect(await waitUntil { model.phase == .connected })
        model.isWindowKey = true

        model.clipboardEnabled = false
        #expect(model.clipboardState == .off)
        pasteboard.copy("not shared")
        model.pollClipboard()
        var bells = 0
        model.onBell = { bells += 1 }
        session.yield(.clipboardText("guest text"))
        session.yield(.clipboardText("guest text"))
        session.yield(.bell)
        #expect(await waitUntil { bells == 1 })
        #expect(pasteboard.text == "not shared")
        #expect(session.clipboardTexts.isEmpty)
        model.stop()
    }

    @Test func localCopyIsOfferedToTheGuestOnceAndItsEchoIsIgnored() async throws {
        let pasteboard = FakeVNCPasteboard()
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings(),
                                    pasteboard: pasteboard)
        model.start()
        #expect(await waitUntil { model.phase == .connected })
        model.isWindowKey = true

        pasteboard.copy("copied on the Mac")
        model.pollClipboard()
        #expect(await waitUntil { session.clipboardTexts == ["copied on the Mac"] })
        #expect(model.clipboardState == .sent(bytes: "copied on the Mac".utf8.count))

        // The guest reports the same text: an echo, not a new pasteboard write.
        var bells = 0
        model.onBell = { bells += 1 }
        session.yield(.clipboardText("copied on the Mac"))
        session.yield(.clipboardText("copied on the Mac"))
        session.yield(.bell)
        #expect(await waitUntil { bells == 1 })
        #expect(model.clipboardState == .sent(bytes: "copied on the Mac".utf8.count))
        #expect(pasteboard.text == "copied on the Mac")
        #expect(pasteboard.writes == 0)

        // Polling again must not bounce the guest's own text back.
        model.pollClipboard()
        #expect(session.clipboardTexts.count == 1)
        model.stop()
    }

    @Test func guestTextIsWrittenToThePasteboardOnceAndNotSentBack() async throws {
        let pasteboard = FakeVNCPasteboard()
        let session = FakeVNCConsoleSession()
        let connector = FakeVNCConnector(makeSession: { session })
        let model = VNCConsoleModel(connector: connector, settings: isolatedSettings(),
                                    pasteboard: pasteboard)
        model.start()
        #expect(await waitUntil { model.phase == .connected })
        model.isWindowKey = true

        session.yield(.clipboardText("from the guest"))
        #expect(await waitUntil { pasteboard.text == "from the guest" })
        #expect(pasteboard.writes == 1)

        // A duplicate event does not rewrite the pasteboard.
        var bells = 0
        model.onBell = { bells += 1 }
        session.yield(.clipboardText("from the guest"))
        session.yield(.clipboardText("from the guest"))
        session.yield(.bell)
        #expect(await waitUntil { bells == 1 })
        #expect(pasteboard.writes == 1)

        // Polling sees our own write but offers nothing back to the guest.
        model.pollClipboard()
        #expect(session.clipboardTexts.isEmpty)
        model.stop()
    }

    // MARK: - Mac → RFB key mapping

    @Test func commandEditingChordsBecomeGuestControlChords() throws {
        #expect(VNCInputMapping.isCommandEditingChord(keyCode: UInt16(kVK_ANSI_C), modifierFlags: [.command]))
        #expect(VNCInputMapping.isCommandEditingChord(keyCode: UInt16(kVK_ANSI_V), modifierFlags: [.command]))
        #expect(VNCInputMapping.isCommandEditingChord(keyCode: UInt16(kVK_ANSI_X), modifierFlags: [.command]))
        #expect(!VNCInputMapping.isCommandEditingChord(keyCode: UInt16(kVK_ANSI_C), modifierFlags: [.command, .shift]))
        #expect(!VNCInputMapping.isCommandEditingChord(keyCode: UInt16(kVK_ANSI_C), modifierFlags: []))
        #expect(!VNCInputMapping.isCommandEditingChord(keyCode: UInt16(kVK_ANSI_S), modifierFlags: [.command]))

        let expected: [(UInt16, String, UInt32)] = [
            (UInt16(kVK_ANSI_C), "c", 0x63),
            (UInt16(kVK_ANSI_V), "v", 0x76),
            (UInt16(kVK_ANSI_X), "x", 0x78),
        ]
        for (keyCode, character, keysym) in expected {
            let steps = VNCInputMapping.editingChordSteps(keyCode: keyCode, characters: character,
                                                          shift: false, isRepeat: false)
            #expect(steps == [
                .keysym(VNCInputMapping.Keysym.controlLeft, down: true),
                .keysym(keysym, down: true),
                .keysym(keysym, down: false),
                .keysym(VNCInputMapping.Keysym.controlLeft, down: false),
            ])
            // Holding the chord must not repeat copy/paste.
            #expect(VNCInputMapping.editingChordSteps(keyCode: keyCode, characters: character,
                                                      shift: false, isRepeat: true).isEmpty)
            // No Command/Super keysym is part of the chord.
            #expect(!steps.contains { $0.keysym == VNCInputMapping.Keysym.superLeft })
        }
    }

    @Test func reservedCommandChordsStayLocal() {
        for keyCode in [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_Tab, kVK_Space] {
            #expect(VNCInputMapping.isReservedCommandChord(keyCode: UInt16(keyCode),
                                                           charactersIgnoringModifiers: nil))
        }
        #expect(VNCInputMapping.isReservedCommandChord(keyCode: UInt16(kVK_ANSI_Slash),
                                                       charactersIgnoringModifiers: "?"))
        #expect(!VNCInputMapping.isReservedCommandChord(keyCode: UInt16(kVK_ANSI_C),
                                                        charactersIgnoringModifiers: "c"))
    }

    @Test func commandChordsThatAreNotEditingAreForwardedThroughTheNormalMapping() {
        #expect(VNCInputMapping.forwardedCommandKeysym(keyCode: UInt16(kVK_ANSI_F), characters: nil) == 0x66)
        #expect(VNCInputMapping.forwardedCommandKeysym(keyCode: UInt16(kVK_LeftArrow), characters: nil) == 0xFF51)
        #expect(VNCInputMapping.forwardedCommandKeysym(keyCode: UInt16(kVK_ANSI_F), characters: "f") == 0x66)
    }

    // MARK: - Aspect-fit geometry

    @Test func aspectFitCentersTheGuestImage() {
        let wide = VNCView.aspectFitRect(imageSize: CGSize(width: 1920, height: 1080),
                                         in: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        #expect(abs(wide.width - 1000) < 0.001)
        #expect(abs(wide.height - 562.5) < 0.001)
        #expect(abs(wide.minY - (1000 - 562.5) / 2) < 0.001)

        let tall = VNCView.aspectFitRect(imageSize: CGSize(width: 800, height: 1600),
                                         in: CGRect(x: 0, y: 0, width: 1200, height: 600))
        #expect(abs(tall.width - 300) < 0.001)
        #expect(abs(tall.height - 600) < 0.001)
        #expect(abs(tall.minX - (1200 - 300) / 2) < 0.001)

        #expect(VNCView.aspectFitRect(imageSize: .zero, in: CGRect(x: 0, y: 0, width: 10, height: 10)) == .zero)
    }

    @Test func pointerPositionsMapToGuestPixelsAndClampToTheEdges() throws {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 1000)
        let image = CGSize(width: 1920, height: 1080)
        // Letterbox bars are above/below; clicking inside maps to guest pixels.
        let center = try #require(VNCView.guestPoint(for: CGPoint(x: 500, y: 500),
                                                     imageSize: image, viewBounds: bounds))
        #expect(center.x == 960)
        #expect(center.y == 540)

        // Outside the image the coordinate clamps to the nearest edge.
        let topLeft = try #require(VNCView.guestPoint(for: CGPoint(x: -50, y: -50),
                                                      imageSize: image, viewBounds: bounds))
        #expect(topLeft.x == 0)
        #expect(topLeft.y == 0)
        let bottomRight = try #require(VNCView.guestPoint(for: CGPoint(x: 2000, y: 2000),
                                                          imageSize: image, viewBounds: bounds))
        #expect(bottomRight.x == 1919)
        #expect(bottomRight.y == 1079)
    }

    // MARK: - Proxmox VNC transport (no network)

    @Test func vncProxyModelKeepsSecretsOutOfDescriptions() {
        let proxy = ProxmoxVNCProxy(port: 5901, ticket: "PVEVNC:topsecret",
                                    password: "hunter2", user: "root@pam")
        let desc = String(describing: proxy)
        #expect(desc.contains("<redacted>"))
        #expect(!desc.contains("topsecret"))
        #expect(!desc.contains("hunter2"))
        #expect(proxy.vncPassword == "hunter2")

        let legacy = ProxmoxVNCProxy(port: 5901, ticket: "abcdefgh:signature")
        #expect(legacy.vncPassword == "abcdefgh")
        let noColon = ProxmoxVNCProxy(port: 5901, ticket: "abcdefgh")
        #expect(noColon.vncPassword == "abcdefgh")
    }

    @Test func vncWebSocketRequestUsesTheAPITokenAndEncodesTheTicket() throws {
        let server = ProxmoxServer(name: "test", host: "pve.example.com",
                                   tokenID: "root@pam!spice")
        let client = try ProxmoxClient(server: server,
                                       secret: "5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f")
        let proxy = ProxmoxVNCProxy(port: 5927, ticket: "PVEVNC:abc+/=&")
        let request = try client.vncWebSocketRequest(node: "pve-node1", vmid: 101, proxy: proxy)

        #expect(request.url?.scheme == "wss")
        #expect(request.url?.host == "pve.example.com")
        #expect(request.url?.port == 8006) // API port, not the QEMU VNC port
        #expect(request.url?.path == "/api2/json/nodes/pve-node1/qemu/101/vncwebsocket")
        let url = try #require(request.url)
        let components = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false))
        #expect(components.percentEncodedQuery == "port=5927&vncticket=PVEVNC%3Aabc%2B%2F%3D%26")
        #expect(request.value(forHTTPHeaderField: "Authorization")
            == "PVEAPIToken=root@pam!spice=5f0e6c6e-2a3b-4c5d-8e9f-0a1b2c3d4e5f")
    }

    @Test func vncConsoleRecommendationFollowsTheDisplayAdapter() {
        #expect(!ProxmoxDisplay(vga: "qxl").prefersVNCConsole)
        #expect(!ProxmoxDisplay(vga: "qxl2").prefersVNCConsole)
        for vga in ["virtio", "virtio-gl", "std", "cirrus", "vmware"] {
            #expect(ProxmoxDisplay(vga: vga).prefersVNCConsole)
        }
        #expect(ProxmoxDisplay(vga: nil).prefersVNCConsole) // absent = standard VGA
    }

    @Test func vncWarningsSkipSPICEOnlyAdviceButKeepDiscHints() {
        let config = ProxmoxVMConfig(json: [
            "vga": "virtio",
            "agent": "0",
            "ide2": "local:iso/installer.dmg,media=cdrom",
        ])
        let warnings = ProxmoxStore.vncWarnings(for: config)
        #expect(warnings.contains(.discImageIsDMG(fileName: "installer.dmg")))
        #expect(!warnings.contains(.displayIsNotSPICE(.virtioGPU)))
        #expect(!warnings.contains(.guestAgentDisabled))
    }

    // MARK: - Helpers

    private func isolatedSettings() -> AppSettings {
        let suite = "vnc-console-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults, persistChanges: false)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool, iterations: Int = 20_000) async -> Bool {
        for _ in 0..<iterations {
            if condition() { return true }
            await Task.yield()
        }
        return false
    }
}

// MARK: - Fakes

private enum VNCConsoleTestError: Error, LocalizedError {
    case authentication

    var errorDescription: String? { "VNC authentication failed (test)." }
}

@MainActor
private final class FakeVNCConnector: VNCConsoleConnector {
    let title = "VM 101"
    let endpointDescription = "pve.example.com:8006 · VNC 101"
    private(set) var openCount = 0
    private(set) var openRequests: [Bool] = []
    private(set) var sessions: [FakeVNCConsoleSession] = []
    var openError: (any Error)?
    private let makeSession: () -> FakeVNCConsoleSession

    init(makeSession: @escaping () -> FakeVNCConsoleSession = { FakeVNCConsoleSession() }) {
        self.makeSession = makeSession
    }

    func openSession(clipboardEnabled: Bool) async throws -> any VNCConsoleSession {
        openCount += 1
        openRequests.append(clipboardEnabled)
        if let openError { throw openError }
        let session = makeSession()
        sessions.append(session)
        return session
    }
}

/// Fake console session: records input in one ordered log and lets tests script events.
@MainActor
private final class FakeVNCConsoleSession: VNCConsoleSession {
    nonisolated let events: AsyncStream<VNCConsoleEvent>
    private nonisolated let continuation: AsyncStream<VNCConsoleEvent>.Continuation

    private(set) var started = false
    private(set) var closed = false
    private(set) var log: [String] = []
    private(set) var clipboardTexts: [String] = []

    init() {
        (events, continuation) = AsyncStream.makeStream(of: VNCConsoleEvent.self)
    }

    func start() async throws { started = true }
    func close() async {
        guard !closed else { return }
        closed = true
        continuation.finish()
    }

    func sendPointerEvent(x: Int, y: Int, buttonMask: UInt8) async throws {
        log.append("pointer \(x),\(y) \(buttonMask)")
    }

    func sendKeyEvent(keysym: UInt32, down: Bool) async throws {
        log.append("key 0x\(String(keysym, radix: 16)) \(down ? "down" : "up")")
    }

    func sendKeyEvent(forMacKeyCode keyCode: UInt16, characters: String?, down: Bool) async throws {
        log.append("macKey \(keyCode) \(down ? "down" : "up")")
    }

    func setClipboardText(_ text: String) async throws {
        clipboardTexts.append(text)
    }

    func yield(_ event: VNCConsoleEvent) {
        continuation.yield(event)
    }
}

@MainActor
private final class FakeVNCPasteboard: VNCClipboardPasteboard {
    private(set) var text: String?
    private(set) var changeCount = 0
    private(set) var writes = 0

    func string() -> String? { text }

    @discardableResult
    func setString(_ text: String) -> Bool {
        self.text = text
        changeCount += 1
        writes += 1
        return true
    }

    /// Simulates another app copying text (a `changeCount` bump without a write).
    func copy(_ text: String) {
        self.text = text
        changeCount += 1
    }
}
