import AppKit
import SpiceKit
import Testing
@testable import SpiceClient

/// Geometry, debounce and duplicate-suppression without a live SPICE server or guest agent.
@Suite(.serialized)
@MainActor
struct GuestResizeTests {
    // MARK: Geometry (pure)

    @Test func geometryUsesPointsUnlessRetinaIsEnabled() {
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: 2, retina: false) ==
                GuestResizeTarget(width: 640, height: 480))
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: 2, retina: true) ==
                GuestResizeTarget(width: 1280, height: 960))
        // Moving the window to a 1x monitor changes the Retina target; points mode does not.
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: 1, retina: true) ==
                GuestResizeTarget(width: 640, height: 480))
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: 1, retina: false) ==
                GuestResizeTarget(width: 640, height: 480))
        // The complete-set request path rounds the width down to an even value.
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 641.9, height: 480.9),
                                           backingScale: 1, retina: false) ==
                GuestResizeTarget(width: 640, height: 480))
    }

    @Test func geometryRejectsUnusableSizes() {
        let backing: CGFloat = 2
        let nan = CGFloat.nan, infinity = CGFloat.infinity
        for size in [CGSize.zero, CGSize(width: -640, height: 480), CGSize(width: nan, height: 480),
                     CGSize(width: infinity, height: 480), CGSize(width: 1, height: 480),
                     CGSize(width: 640, height: 0), CGSize(width: 16_386, height: 480),
                     CGSize(width: 640, height: 16_386)] {
            #expect(GuestResizeGeometry.target(viewSize: size, backingScale: backing, retina: false) == nil,
                    "unusable view size \(size)")
        }
        // Retina mode validates the backing scale; points mode does not need it.
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: nan, retina: true) == nil)
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: 0, retina: true) == nil)
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 640, height: 480),
                                           backingScale: nan, retina: false) != nil)
        // The limit itself is still accepted.
        #expect(GuestResizeGeometry.target(viewSize: CGSize(width: 16_384, height: 16_384),
                                           backingScale: 1, retina: false) ==
                GuestResizeTarget(width: 16_384, height: 16_384))
    }

    @Test func policyGatesAutomaticAndManualTriggers() {
        #expect(GuestResizePolicy.allowsAutomatic(isConnected: true, agentConnected: true, settingEnabled: true))
        #expect(!GuestResizePolicy.allowsAutomatic(isConnected: false, agentConnected: true, settingEnabled: true))
        #expect(!GuestResizePolicy.allowsAutomatic(isConnected: true, agentConnected: false, settingEnabled: true))
        #expect(!GuestResizePolicy.allowsAutomatic(isConnected: true, agentConnected: true, settingEnabled: false))
        // The manual fallback is independent of the automatic preference.
        #expect(GuestResizePolicy.allowsManual(isConnected: true, agentConnected: true))
        #expect(!GuestResizePolicy.allowsManual(isConnected: true, agentConnected: false))
        #expect(!GuestResizePolicy.allowsManual(isConnected: false, agentConnected: true))
    }

    // MARK: Complete-set deduplication

    @Test func prepareResizeCoalescesIdenticalSetsUntilTopologyChanges() throws {
        let controller = makeDisplayController()
        defer { controller.stop() }
        let primary = try #require(controller.displayView)
        let displays = try #require(controller.displays)
        makeReady(displays, controller: controller, surfaceWidth: 8, surfaceHeight: 4)
        controller.handle(.monitorsConfig([head(0)]))

        let first = try #require(displays.prepareResize(of: primary, width: 640, height: 480))
        displays.markResizeRequestQueued(first)
        #expect(displays.prepareResize(of: primary, width: 640, height: 480) == nil,
                "identical automatic request must not reach the agent again")
        #expect(displays.prepareResize(of: primary, width: 640, height: 480, force: true) != nil,
                "the manual fallback always re-sends")

        // Repeating the same metadata does not retire the queued set (QA3-06).
        controller.handle(.monitorsConfig([head(0)]))
        #expect(displays.prepareResize(of: primary, width: 640, height: 480) == nil)

        // A real topology change retires it, and a rejected admission allows a retry.
        controller.handle(.monitorsConfig([head(0, width: 6, height: 4)]))
        let retry = try #require(displays.prepareResize(of: primary, width: 640, height: 480))
        displays.resizeRequestRejected(retry)
        #expect(displays.prepareResize(of: primary, width: 640, height: 480) != nil)
    }

    @Test func prepareResizeSkipsANoOpAndForcesItManually() throws {
        let controller = makeDisplayController()
        defer { controller.stop() }
        let primary = try #require(controller.displayView)
        let displays = try #require(controller.displays)
        makeReady(displays, controller: controller, surfaceWidth: 640, surfaceHeight: 480)
        controller.handle(.monitorsConfig([head(0, width: 640, height: 480)]))

        #expect(displays.prepareResize(of: primary, width: 640, height: 480) == nil,
                "the guest already matches the window")
        #expect(displays.prepareResize(of: primary, width: 640, height: 480, force: true) != nil)
    }

    // MARK: Debounce and re-arm through SessionController

    @Test func windowAndDrawableTriggersCoalesceIntoOneDebouncedRequest() async throws {
        let log = ResizeRequestLog()
        let controller = makeReadyController(log: log)
        defer { controller.stop() }
        let view = try #require(controller.displayView)

        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1)
        #expect(log.layouts.first?.monitors == [GuestMonitor(id: 0, width: 640, height: 480, x: 0, y: 0)])
        #expect(log.authorizations.first?.allSatisfy(\.isCurrent) == true)

        // Repeated notifications for the same window size must not spam the agent.
        for _ in 0..<8 { controller.displayView(view, didResizeTo: CGSize(width: 1280, height: 960)) }
        try await Task.sleep(for: .milliseconds(120))
        #expect(log.layouts.count == 1)

        // A new window size produces exactly one debounced request.
        view.setFrameSize(NSSize(width: 800, height: 600))
        for _ in 0..<3 { controller.displayView(view, didResizeTo: CGSize(width: 1600, height: 1200)) }
        await waitUntil { log.layouts.count == 2 }
        #expect(log.layouts.count == 2)
        #expect(log.layouts.last?.monitors == [GuestMonitor(id: 0, width: 800, height: 600, x: 0, y: 0)])
    }

    @Test func topologyChangeReArmsThePendingResizeInsteadOfDroppingIt() async throws {
        let log = ResizeRequestLog()
        let controller = makeReadyController(log: log)
        defer { controller.stop() }

        // Race a server topology update into the debounce window. Before the fix this
        // cancelled the only scheduled request and never re-armed it.
        controller.handle(.monitorsConfig([head(0)]))

        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1, "the resize must survive a topology event")
        #expect(log.layouts.first?.monitors == [GuestMonitor(id: 0, width: 640, height: 480, x: 0, y: 0)])
    }

    @Test func guestEchoStopsAutomaticRequestsButManualStillForces() async throws {
        let log = ResizeRequestLog()
        let controller = makeReadyController(log: log)
        defer { controller.stop() }

        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1)

        // The guest applied it: server recreates the surface and echoes the new size.
        controller.handle(.topologyAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.primarySurfaceCreated(surfaceID: 0, width: 640, height: 480))
        controller.handle(.monitorsConfig([head(0, width: 640, height: 480)]))
        try await Task.sleep(for: .milliseconds(120))
        #expect(log.layouts.count == 1, "matching guest layout must not trigger a duplicate request")

        // The fallback still sends on demand.
        controller.resizeGuestToWindow()
        await waitUntil { log.layouts.count == 2 }
        #expect(log.layouts.count == 2)
    }

    @Test func manualFallbackIsHarmlessWithoutAnAgent() async throws {
        let log = ResizeRequestLog()
        let controller = makeReadyController(log: log)
        defer { controller.stop() }

        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1)
        controller.handle(.agentConnected(false))
        controller.resizeGuestToWindow()
        try await Task.sleep(for: .milliseconds(80))
        #expect(log.layouts.count == 1)
    }

    @Test func failedAdmissionIsRetriedByALaterTrigger() async throws {
        let log = ResizeRequestLog()
        log.accepts = false
        let controller = makeReadyController(log: log)
        defer { controller.stop() }
        let view = try #require(controller.displayView)

        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1)
        log.accepts = true
        view.setFrameSize(NSSize(width: 800, height: 600))
        await waitUntil { log.layouts.count == 2 }
        #expect(log.layouts.count == 2)
        #expect(log.layouts.last?.monitors == [GuestMonitor(id: 0, width: 800, height: 600, x: 0, y: 0)])
    }

    // MARK: Preference changes (QA3-04)

    @Test func changingResizePreferencesAppliesImmediately() async throws {
        let log = ResizeRequestLog()
        let controller = makeReadyController(log: log, automatic: false)
        defer { controller.stop() }
        let settings = controller.sessionSettings
        try await Task.sleep(for: .milliseconds(80))
        #expect(log.layouts.isEmpty, "automatic resizing is off at connect")

        // Enabling the preference mid-session applies without a geometry event.
        settings.resizeGuestWithWindow = true
        controller.sessionPreferencesDidChange()
        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1)
        #expect(log.layouts.first?.monitors == [GuestMonitor(id: 0, width: 640, height: 480, x: 0, y: 0)])

        // Switching to Retina mode immediately re-targets to device pixels.
        settings.useRetinaResolution = true
        controller.sessionPreferencesDidChange()
        await waitUntil { log.layouts.count == 2 }
        #expect(log.layouts.count == 2)
        #expect(log.layouts.last?.monitors == [GuestMonitor(id: 0, width: 1280, height: 960, x: 0, y: 0)])

        // Turning it off cancels the automatic path and sends nothing by itself.
        settings.resizeGuestWithWindow = false
        controller.sessionPreferencesDidChange()
        try await Task.sleep(for: .milliseconds(80))
        #expect(log.layouts.count == 2)
    }

    // MARK: Manual target and attempt classification (QA3-05)

    @Test func manualResizeTargetsTheKeyHeadAndClassifiesNoOps() async throws {
        let log = ResizeRequestLog()
        let controller = makeDisplayController(log: log)
        defer { controller.stop() }
        let primary = try #require(controller.displayView)
        let displays = try #require(controller.displays)
        displays.setMainAuthorization(MonitorResizeAuthority().advance())
        displays.expectChannels([0])
        displays.setMonitorConfigurationSupport(channel: 0, supported: true)
        controller.handle(.topologyAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.primarySurfaceCreated(surfaceID: 0, width: 8, height: 4))
        controller.handle(.monitorsConfig([head(0), head(1, x: 4)]))
        let secondary = try #require(displays.windows[.init(channel: 0, head: 1)])
        primary.setFrameSize(NSSize(width: 640, height: 480))
        secondary.view.setFrameSize(NSSize(width: 320, height: 240))

        // Key-window resolution: session window -> primary head, head window -> that head.
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.window = window
        defer { window.close() }
        #expect(controller.displayView(forKeyWindow: window) === primary)
        #expect(controller.displayView(forKeyWindow: secondary.window) === secondary.view)
        #expect(controller.displayView(forKeyWindow: nil) === primary)
        let unrelated = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                                 styleMask: [.titled], backing: .buffered, defer: false)
        unrelated.isReleasedWhenClosed = false
        defer { unrelated.close() }
        #expect(controller.displayView(forKeyWindow: unrelated) === primary)

        controller.handle(.state(.connected))
        controller.handle(.agentConnected(true))

        // A manual request from a secondary head resizes that head, not the primary.
        let secondaryAttempt = await controller.performResizeToWindow(view: secondary.view)
        #expect(secondaryAttempt == .queued)
        #expect(log.layouts.last?.monitors == [GuestMonitor(id: 0, width: 4, height: 4, x: 0, y: 0),
                                              GuestMonitor(id: 1, width: 320, height: 240, x: 4, y: 0)])
        // Manual force still targets the primary when asked, keeping the other head.
        let primaryAttempt = await controller.performResizeToWindow(view: primary)
        #expect(primaryAttempt == .queued)
        #expect(log.layouts.last?.monitors == [GuestMonitor(id: 0, width: 640, height: 480, x: 0, y: 0),
                                              GuestMonitor(id: 1, width: 320, height: 240, x: 640, y: 0)])

        // A local skip is not reported as a guest rejection; only a refused admission is.
        let fresh = makeDisplayController(log: ResizeRequestLog())
        defer { fresh.stop() }
        let freshView = try #require(fresh.displayView)
        fresh.handle(.state(.connected))
        fresh.handle(.agentConnected(true))
        let skipped = await fresh.performResizeToWindow(view: freshView)
        #expect(skipped == .skipped)

        log.accepts = false
        let rejected = await controller.performResizeToWindow(view: primary)
        #expect(rejected == .rejected)
    }

    // MARK: Topology identity (QA3-06)

    @Test func unchangedTopologyEventsDoNotResendTheIdenticalSet() async throws {
        let log = ResizeRequestLog()
        let controller = makeReadyController(log: log)
        defer { controller.stop() }

        await waitUntil { log.layouts.count == 1 }
        #expect(log.layouts.count == 1)

        // A bare authorization advance and a repeated identical MONITORS_CONFIG do not
        // change which monitors the complete set describes: no duplicate request.
        controller.handle(.topologyAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.monitorsConfig([head(0)]))
        try await Task.sleep(for: .milliseconds(120))
        #expect(log.layouts.count == 1)

        // A real topology change still allows a fresh request.
        controller.handle(.topologyAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.monitorsConfig([head(0, width: 6, height: 4)]))
        await waitUntil { log.layouts.count == 2 }
        #expect(log.layouts.count == 2)
        #expect(log.layouts.last?.monitors == [GuestMonitor(id: 0, width: 640, height: 480, x: 0, y: 0)])
    }

    // MARK: AppKit notifications

    @Test func windowAndScreenNotificationsReportGeometryAndStopRemovesObservers() throws {
        let renderer = try MetalRenderer()
        let view = RemoteDisplayView(renderer: renderer)
        let recorder = ResizeRecorder()
        view.delegate = recorder
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        defer { window.close() }

        let expected = CGSize(width: view.bounds.width * window.backingScaleFactor,
                              height: view.bounds.height * window.backingScaleFactor)
        for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                     NSWindow.didChangeScreenNotification] {
            recorder.sizes.removeAll()
            NotificationCenter.default.post(name: name, object: window)
            #expect(!recorder.sizes.isEmpty, "\(name.rawValue) must report the drawable size")
            #expect(recorder.sizes.allSatisfy { $0 == expected })
        }
        recorder.sizes.removeAll()
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(!recorder.sizes.isEmpty, "display reconfiguration must report the drawable size")

        view.stop()
        recorder.sizes.removeAll()
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: window)
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
        #expect(recorder.sizes.isEmpty, "stop() must remove every geometry observer")
    }

    // MARK: Helpers

    private func makeDisplayController() -> SessionController {
        let settings = AppSettings(persistChanges: false)
        settings.resizeGuestWithWindow = false
        return SessionController(profile: ConnectionProfile(host: "display.example.invalid"), settings: settings)
    }

    /// Main-channel and display metadata in the order a normal connect delivers them.
    private func makeReady(_ displays: SessionDisplays, controller: SessionController,
                           surfaceWidth: Int, surfaceHeight: Int) {
        displays.setMainAuthorization(MonitorResizeAuthority().advance())
        displays.expectChannels([0])
        displays.setMonitorConfigurationSupport(channel: 0, supported: true)
        controller.handle(.topologyAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.primarySurfaceCreated(surfaceID: 0, width: surfaceWidth, height: surfaceHeight))
    }

    private func makeReadyController(log: ResizeRequestLog, automatic: Bool = true) -> SessionController {
        let settings = AppSettings(persistChanges: false)
        settings.resizeGuestWithWindow = automatic
        settings.useRetinaResolution = false
        let controller = SessionController(
            profile: ConnectionProfile(host: "display.example.invalid"),
            settings: settings,
            resizeDebounce: .milliseconds(20),
            resizeRequestPerformer: { layout, authorizations in
                await log.perform(layout, authorizations: authorizations)
            })
        controller.displayView?.setFrameSize(NSSize(width: 640, height: 480))
        controller.handle(.monitorResizeAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.displayChannels([0]))
        controller.handle(.displayMonitorConfiguration(channel: 0, supported: true))
        controller.handle(.topologyAuthorization(MonitorResizeAuthority().advance()))
        controller.handle(.primarySurfaceCreated(surfaceID: 0, width: 8, height: 4))
        controller.handle(.monitorsConfig([head(0)]))
        controller.handle(.state(.connected))
        controller.handle(.agentConnected(true))
        return controller
    }

    /// Automatic resizing off, but with an injected request log for manual attempts.
    private func makeDisplayController(log: ResizeRequestLog) -> SessionController {
        let settings = AppSettings(persistChanges: false)
        settings.resizeGuestWithWindow = false
        return SessionController(
            profile: ConnectionProfile(host: "display.example.invalid"),
            settings: settings,
            resizeRequestPerformer: { layout, authorizations in
                await log.perform(layout, authorizations: authorizations)
            })
    }

    private func head(_ id: UInt32, width: UInt32 = 4, height: UInt32 = 4, x: UInt32 = 0) -> MonitorHead {
        MonitorHead(monitorID: id, surfaceID: 0, width: width, height: height, x: x, y: 0, flags: 0)
    }

    private func waitUntil(timeout: Duration = .seconds(3), _ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !condition() {
            if clock.now >= deadline { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

/// Records automatic complete-set requests instead of talking to a SPICE server.
@MainActor
private final class ResizeRequestLog {
    var layouts: [GuestMonitorLayout] = []
    var authorizations: [[MonitorResizeAuthorization]] = []
    var accepts = true

    func perform(_ layout: GuestMonitorLayout, authorizations: [MonitorResizeAuthorization]) async -> Bool {
        layouts.append(layout)
        self.authorizations.append(authorizations)
        return accepts
    }
}

@MainActor
private final class ResizeRecorder: RemoteDisplayViewDelegate {
    var sizes: [CGSize] = []

    func displayView(_ view: RemoteDisplayView, send event: InputEvent) {}
    func displayView(_ view: RemoteDisplayView, perform action: HotkeyAction) {}
    func displayView(_ view: RemoteDisplayView, didResizeTo pixelSize: CGSize) { sizes.append(pixelSize) }
    func displayView(_ view: RemoteDisplayView, didDropFiles urls: [URL]) {}
}
