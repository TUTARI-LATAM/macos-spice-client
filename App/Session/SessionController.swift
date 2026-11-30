import AppKit
import Observation
import SpiceKit
import os

/// Glue between one `SpiceSession` and its window: consumes session streams on the main
/// actor, feeds the renderer, and forwards input from the display view.
@MainActor
@Observable
final class SessionController: RemoteDisplayViewDelegate {
    enum Phase: Equatable {
        case connecting
        case connected
        /// The connection dropped; another attempt follows (M8).
        case reconnecting(ReconnectProgress)
        case ended(String?)
    }

    struct ReconnectProgress: Equatable {
        var attempt: Int
        var maxAttempts: Int
        /// Waiting for the Mac to get a network connection back.
        var waitingForNetwork = false
        /// When the next attempt starts (`nil`: starting now).
        var retryAt: Date?
    }

    /// Why the last session ended, for the ended screen.
    enum EndKind: Equatable {
        case networkLost
        case serverEnded
        case authentication
        case vmNotRunning
        case failed
    }

    let id = UUID()
    let profile: ConnectionProfile
    let origin: SessionOrigin
    private(set) var phase: Phase = .connecting
    private(set) var title: String
    private(set) var clientMouseMode = true
    private(set) var agentConnected = false
    /// The guest agent advertises clipboard-by-demand (needs spice-vdagent in the guest).
    /// The Clipboard toolbar item reflects this live so the user can see why sharing is
    /// unavailable without opening Settings.
    private(set) var clipboardAvailable = false
    var displayNotice: String?
    private(set) var isAuthenticationFailure = false
    private(set) var endKind: EndKind = .failed
    /// This session is itself an attempt to reconnect a dropped one.
    let reconnect: ReconnectContext?

    let usb: USBController
    /// The Proxmox VM behind this session, when the `.vv` came from Proxmox.
    let vmRef: ProxmoxVMRef?
    /// Guest OS reported by the Proxmox API for this VM (best effort; nil for manual files).
    /// Used only for OS-aware guidance, never for security or attachment policy.
    let guestOS: ProxmoxGuestOS?
    var powerError: String?
    private(set) var powerBusy = false
    let smartcard: SmartcardController
    /// Folder sharing over the SPICE webdav channel for this session (AGENTS.md §7f).
    /// The controller owns the folder choice and its security scope; the session serves it.
    let folderShare: FolderShareController
    /// Effective clipboard sharing for this session: the General default until the user
    /// chooses otherwise from the session toolbar, then a nonpersistent session override.
    let clipboardSharing: ClipboardSharingPreference
    @ObservationIgnored let clipboard: ClipboardController
    let audio: AudioController
    let files: FileTransferController
    @ObservationIgnored let displayView: RemoteDisplayView?
    @ObservationIgnored private let session: SpiceSession
    @ObservationIgnored private var tasks: [Task<Void, Never>] = []
    @ObservationIgnored private var resizeTask: Task<Void, Never>?
    @ObservationIgnored private var agentResizeEpoch: UInt64 = 0
    /// Debounce interval for automatic triggers; injectable for hosted tests.
    @ObservationIgnored private let resizeDebounce: Duration
    /// Agent message admission for one prepared complete set; injectable for hosted tests.
    @ObservationIgnored private let resizeRequestPerformer: @MainActor (GuestMonitorLayout, [MonitorResizeAuthorization]) async -> Bool
    @ObservationIgnored private(set) var displays: SessionDisplays?
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let log = Logger(subsystem: "com.pawelwiecaszek.spiceclient", category: "session")
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored let recovery: SessionRecoveryEnvironment
    private var policy: ReconnectPolicy { recovery.policy }
    /// The original profile had no ticket, so it can simply be used again.
    @ObservationIgnored private let reusableProfile: Bool
    @ObservationIgnored private var connectedAt: Date?
    @ObservationIgnored private var reconnectTask: Task<Void, Never>?
    @ObservationIgnored private var restoreTask: Task<Void, Never>?
    @ObservationIgnored private var isStopped = false
    @ObservationIgnored let ravadaReconnect: @MainActor (RavadaSessionOrigin) async throws -> RavadaReconnectTicket

    init(profile: ConnectionProfile, settings: AppSettings = .shared, reconnect: ReconnectContext? = nil,
         origin: SessionOrigin? = nil, guestOS: ProxmoxGuestOS? = nil,
         recovery: SessionRecoveryEnvironment = .live,
         resizeDebounce: Duration = .milliseconds(300),
         resizeRequestPerformer: (@MainActor (GuestMonitorLayout, [MonitorResizeAuthorization]) async -> Bool)? = nil,
         // A reconnect hands the previous session's shared folder and its security scope to
         // this controller; a new app launch starts with no folder selected.
         folderShareHandoff: FolderShareController.Handoff? = nil,
         ravadaReconnect: @escaping @MainActor (RavadaSessionOrigin) async throws -> RavadaReconnectTicket = {
             try await MainWindowController.shared.reconnectProfile(for: $0)
         }) {
        self.profile = profile
        self.recovery = recovery
        self.ravadaReconnect = ravadaReconnect
        let resolvedOrigin = origin ?? .inferred(from: profile)
        self.origin = resolvedOrigin
        self.settings = settings
        self.reconnect = reconnect
        self.guestOS = guestOS
        reusableProfile = profile.password == nil
        self.title = profile.displayTitle
        self.vmRef = resolvedOrigin.proxmoxReference
        let session = SpiceSession(profile: profile)
        self.session = session
        self.resizeDebounce = resizeDebounce
        self.resizeRequestPerformer = resizeRequestPerformer ?? { layout, authorizations in
            await session.requestGuestMonitorLayout(layout, authorizations: authorizations)
        }
        self.usb = USBController(session: session, profile: profile, guestOS: guestOS)
        self.smartcard = SmartcardController(session: session, usb: usb)
        self.folderShare = FolderShareController(session: session, handoff: folderShareHandoff)
        let clipboardSharing = ClipboardSharingPreference(
            settings: settings, sessionOverride: reconnect?.carryOver.clipboardSharing)
        self.clipboardSharing = clipboardSharing
        self.clipboard = ClipboardController(session: session, sharing: clipboardSharing)
        self.audio = AudioController(session: session, settings: settings)
        self.files = FileTransferController(session: session, guestOS: guestOS)
        if let renderer = try? MetalRenderer() {
            displayView = RemoteDisplayView(renderer: renderer)
        } else {
            displayView = nil
        }
        displayView?.hotkeys = HotkeyMatcher(profile: profile)
        displayView?.sendsCommandToGuest = settings.sendCommandKeyToGuest
        displayView?.mapsCommandEditingToControl = settings.mapCommandEditingToControl
        displayView?.delegate = self
        displayView?.setAccessibilityLabel(String(localized: "Screen of \(profile.displayTitle)"))
        if let displayView { displays = SessionDisplays(owner: self, primary: displayView, settings: settings) }
        if displayView == nil {
            phase = .ended(String(localized: "Metal is not available on this Mac."))
            folderShare.releaseAfterSessionEnd()
        }
        clipboard.isWindowActive = { [weak self] in
            guard let self, NSApp.isActive else { return false }
            return self.window?.isKeyWindow == true || self.displays?.windows.values.contains { $0.window.isKeyWindow } == true
        }
    }

    func start() {
        guard displayView != nil else { return }
        let session = self.session
        tasks.append(Task { [weak self] in
            for await event in session.events { self?.handle(event) }
        })
        tasks.append(Task { [weak self] in
            for await event in session.displayEvents { self?.handle(event) }
        })
        tasks.append(Task { [weak self] in
            for await event in session.cursorEvents { self?.handle(event) }
        })
        tasks.append(Task { [weak self] in
            for await event in session.secondaryDisplayEvents { self?.handle(event) }
        })
        usb.start()
        smartcard.start()
        clipboard.start()
        folderShare.start()
        audio.start()
        let audioSupport = audio.support
        tasks.append(Task {
            await session.configureAudio(audioSupport)
            await session.connect()
        })
    }

    /// Preserve the same preference snapshot when this session reconnects.
    var sessionSettings: AppSettings { settings }

    // MARK: Proxmox power control

    /// A server with an API token is configured for this session's VM.
    var canControlPower: Bool {
        guard let vmRef else { return false }
        return ProxmoxStore.shared.server(forHost: vmRef.apiHost) != nil
    }

    func power(_ action: ProxmoxPowerAction) {
        guard let vmRef, !powerBusy, ProxmoxStore.confirm(action, vmName: title) else { return }
        powerBusy = true
        Task {
            defer { powerBusy = false }
            do {
                try await ProxmoxStore.shared.perform(action, on: vmRef)
            } catch {
                powerError = (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    /// Starts the VM if it is off, then opens a fresh session and closes this window.
    /// Starts (or resumes) the VM if needed, then reconnects in this window.
    func startAndReconnect() {
        guard let vmRef, !powerBusy, let server = ProxmoxStore.shared.server(forHost: vmRef.apiHost) else { return }
        powerBusy = true
        Task {
            defer { powerBusy = false }
            do {
                let client = try ProxmoxStore.shared.client(for: server)
                let status = try await client.status(node: vmRef.node, vmid: vmRef.vmid)
                if status != "running" {
                    try await client.perform(status == "paused" ? .resume : .start, node: vmRef.node, vmid: vmRef.vmid)
                    for _ in 0..<60 where try await client.status(node: vmRef.node, vmid: vmRef.vmid) != "running" {
                        try await Task.sleep(for: .seconds(1))
                    }
                }
                reconnectNow()
            } catch {
                powerError = (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }

    func stop() {
        isStopped = true
        reconnectTask?.cancel()
        restoreTask?.cancel()
        displayView?.stop()
        displays?.stop()
        usb.stop()
        smartcard.stop()
        clipboard.stop()
        folderShare.stop()
        audio.stop()
        files.cancel()
        let session = self.session
        Task { await session.disconnect() }
        resizeTask?.cancel()
    }

    /// Terminal end: this controller will never be replaced, so the shared folder
    /// and its security scope must not be kept for a reconnect handoff.
    private func endForGood(_ message: String?) {
        phase = .ended(message)
        folderShare.releaseAfterSessionEnd()
    }

    // MARK: Reconnect (M8)

    /// The session can be reconnected without the user fetching a new connection file:
    /// Proxmox hands out fresh tickets through the API, and ticket-less servers take the
    /// same settings again. One-time tickets from a downloaded `.vv` are wiped after use.
    var canReconnect: Bool {
        if case .ravada(let identity) = origin { return identity.hasMachineIdentity }
        if vmRef != nil, canControlPower { return true }
        return reusableProfile
    }

    /// Automatic recovery also requires the user’s session preference.
    var canReconnectAutomatically: Bool {
        return canReconnect
    }

    func openRavadaPortal() {
        guard case .ravada(let identity) = origin else { return }
        MainWindowController.shared.showPortal(profileID: identity.profileID)
    }

    /// The last failure, kept for the ended screen when reconnecting is cancelled.
    @ObservationIgnored private var lastFailureMessage: String?
    @ObservationIgnored private var reconnectCancelled = false

    private func sessionEnded(_ failure: SessionFailure?) {
        guard !reconnectCancelled else { return }
        isAuthenticationFailure = failure?.isAuthenticationFailure ?? false
        lastFailureMessage = failure?.message
        endKind = Self.kind(of: failure)
        guard let failure else {
            endForGood(nil)
            return
        }
        let wasConnected = connectedAt != nil
        let stable = connectedAt.map { Date.now.timeIntervalSince($0) >= Double(policy.stableAfter.components.seconds) } ?? false
        // A reconnection that didn't stay up continues the count; anything else starts over.
        let recovering = reconnect != nil && !stable
        let permitted: Bool
        if case .ravada = origin {
            permitted = RavadaRecoveryPolicy.shouldReconnect(after: failure, wasConnected: wasConnected,
                                                             recovering: reconnect?.automatic == true && !stable)
        } else { permitted = policy.shouldReconnect(after: failure, wasConnected: wasConnected, reconnecting: recovering) }
        let attempt = if let reconnect, !stable { reconnect.attempt + 1 } else { 1 }
        if settings.reconnectAutomatically, canReconnectAutomatically,
           permitted,
           policy.delay(beforeAttempt: attempt) != nil {
            if wasConnected { announce(String(localized: "Connection to \(title) lost. Reconnecting.")) }
            scheduleReconnect(attempt: attempt, carry: currentCarryOver())
        } else {
            endForGood(failure.message)
            announce(String(localized: "Connection to \(title) ended. \(failure.message)"))
        }
    }

    private static func kind(of failure: SessionFailure?) -> EndKind {
        guard let failure else { return .serverEnded }
        if failure.isAuthenticationFailure { return .authentication }
        return switch failure.recovery {
        case .automatic: .networkLost
        case .manual: .serverEnded
        case .none: .failed
        }
    }

    /// Waits for the network and the back-off delay, then makes the attempt.
    private func scheduleReconnect(attempt: Int, carry: SessionCarryOver) {
        guard let delay = policy.delay(beforeAttempt: attempt) else { return }
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            var progress = ReconnectProgress(attempt: attempt, maxAttempts: self?.maxReconnectAttempts ?? 0)
            await self?.waitForRecoveryNetwork(attempt: attempt)
            guard !Task.isCancelled else { return }
            progress.retryAt = Date.now.addingTimeInterval(Double(delay.components.seconds))
            self?.phase = .reconnecting(progress)
            try? await self?.recovery.sleep(delay)
            guard !Task.isCancelled else { return }
            await self?.waitForRecoveryNetwork(attempt: attempt)
            guard !Task.isCancelled else { return }
            await self?.attemptReconnect(attempt: attempt, carry: carry, automatic: true)
        }
    }

    private func waitForRecoveryNetwork(attempt: Int) async {
        while !recovery.isOnline(), !Task.isCancelled {
            phase = .reconnecting(ReconnectProgress(attempt: attempt, maxAttempts: maxReconnectAttempts,
                                                   waitingForNetwork: true))
            await recovery.waitUntilOnline()
        }
    }

    /// Reconnects right away: the Reconnect button, "Try Now", and after starting the VM.
    func reconnectNow() {
        guard !isStopped, canReconnect, phase != .connected else { return }
        if case .reconnecting(let progress) = phase, progress.retryAt == nil, !progress.waitingForNetwork { return }
        let automatic: Bool
        if case .reconnecting = phase { automatic = true } else { automatic = false }
        let attempt = if case .reconnecting(let progress) = phase { progress.attempt } else { 1 }
        phase = .reconnecting(ReconnectProgress(attempt: attempt, maxAttempts: maxReconnectAttempts))
        let carry = currentCarryOver()
        reconnectTask?.cancel()
        reconnectTask = Task { [weak self] in
            if automatic { await self?.waitForRecoveryNetwork(attempt: attempt) }
            await self?.attemptReconnect(attempt: attempt, carry: carry, automatic: automatic)
        }
    }

    var maxReconnectAttempts: Int { policy.delays.count }

    /// Stops reconnecting and shows why the session ended.
    func cancelReconnect() {
        reconnectTask?.cancel()
        reconnectTask = nil
        if phase == .connecting {
            // This session is the attempt: abandon it quietly.
            reconnectCancelled = true
            let session = self.session
            Task { await session.disconnect() }
        }
        if reconnect != nil, connectedAt == nil { endKind = .networkLost }
        endForGood(lastFailureMessage ?? reconnect?.lastFailure)
    }

    private func attemptReconnect(attempt: Int, carry: SessionCarryOver, automatic: Bool = false) async {
        guard !Task.isCancelled, !isStopped else { return }
        if automatic, !settings.reconnectAutomatically { endForGood(lastFailureMessage); return }
        phase = .reconnecting(ReconnectProgress(attempt: attempt, maxAttempts: maxReconnectAttempts))
        let next: ConnectionProfile
        do {
            if case .ravada(let identity) = origin {
                let ticket = try await ravadaReconnect(identity)
                // No await may separate this check from the same-window handoff.
                try ticket.validate()
                next = ticket.profile
                // A broker metadata change must not silently weaken encryption or drop the
                // pinned certificate identity.
                guard TransportSecurity.preservesEncryption(from: profile, to: next) else {
                    throw RavadaBrokerError.portalRequired
                }
            } else if let vmRef, canControlPower {
                next = try await ProxmoxStore.shared.reconnectProfile(for: vmRef)
            } else if reusableProfile {
                next = profile
            } else {
                throw ProxmoxStore.ReconnectError.noAPIAccess
            }
        } catch ProxmoxStore.ReconnectError.notRunning(let status) {
            endKind = .vmNotRunning
            endForGood(status == "paused"
                ? String(localized: "The virtual machine is paused.")
                : String(localized: "The virtual machine isn’t running."))
            return
        } catch {
            guard !Task.isCancelled else { return }
            // The Proxmox API didn't answer either: count it as a failed attempt.
            let message = (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
            lastFailureMessage = message
            let retry = if case .ravada = origin { automatic && RavadaRecoveryPolicy.mayRetry(error) } else { true }
            if settings.reconnectAutomatically, canReconnectAutomatically, retry, policy.delay(beforeAttempt: attempt + 1) != nil {
                scheduleReconnect(attempt: attempt + 1, carry: carry)
            } else {
                if case .ravada = origin { endKind = .failed } else { endKind = .networkLost }
                endForGood(message)
            }
            return
        }
        guard !Task.isCancelled, !isStopped else { return }
        if automatic, !settings.reconnectAutomatically { endForGood(lastFailureMessage); return }
        // Every reconnect branch is subject to the same rule: the Ravada one above keeps its
        // own error category, and the fresh-ticket / reusable-profile profiles are checked
        // here before anything is handed to `replace`.
        guard requirePreservedEncryption(for: next) else { return }
        let context = ReconnectContext(attempt: attempt, automatic: automatic, carryOver: carry,
                                       lastFailure: lastFailureMessage ?? reconnect?.lastFailure)
        SessionWindowManager.shared.replace(self, with: next, context: context)
    }

    /// Enforces the rule that a reconnect never weakens the protection of the session it
    /// replaces (A02): transport encryption/`secure-channels` and the pinned certificate
    /// identity (`ca`, `host-subject`). ``SessionWindowManager/replace(_:with:context:)``
    /// checks it again before swapping the window's controller, so no reconnect path can skip
    /// it.
    ///
    /// - Parameter next: The profile a reconnect would use.
    /// - Returns: `true` when `next` protects at least as much as the current session. When it
    ///   does not, the session ends with the matching user-visible ``ReconnectSecurityError``
    ///   and the caller must not connect.
    @discardableResult
    func requirePreservedEncryption(for next: ConnectionProfile) -> Bool {
        guard let failure = TransportSecurity.protectionFailure(from: profile, to: next) else {
            return true
        }
        let message = failure.errorDescription ?? String(localized: "The session was not reconnected.")
        lastFailureMessage = message
        endKind = .failed
        endForGood(message)
        announce(String(localized: "Connection to \(title) ended. \(message)"))
        return false
    }

    /// What to bring back after reconnecting: shared devices, discs, card, microphone and the
    /// session-scoped clipboard choice.
    private func currentCarryOver() -> SessionCarryOver {
        guard connectedAt != nil else { return reconnect?.carryOver ?? SessionCarryOver() }
        return SessionCarryOver(usbDevices: usb.restorableDeviceIDs, isos: usb.restorableISOs,
                                smartcardReader: smartcard.restorableReader,
                                microphone: audio.microphoneEnabled,
                                clipboardSharing: clipboardSharing.sessionOverride)
    }

    private func restoreCarryOver() {
        guard let carry = reconnect?.carryOver, !carry.isEmpty else { return }
        restoreTask?.cancel()
        restoreTask = Task { [weak self] in
            if carry.microphone { self?.audio.restoreMicrophone() }
            guard !carry.usbDevices.isEmpty || !carry.isos.isEmpty || carry.smartcardReader != nil else { return }
            // usbredir slots and the smartcard channel are announced shortly after connecting.
            for _ in 0..<20 {
                guard let self, self.phase == .connected else { return }
                if self.usb.slotCount > 0 || self.smartcard.isAvailable { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            guard let self, self.phase == .connected else { return }
            self.usb.restore(deviceIDs: carry.usbDevices, isos: carry.isos)
            if let reader = carry.smartcardReader {
                // Leave the USB devices a moment to take their slots first.
                try? await Task.sleep(for: .seconds(1))
                await self.smartcard.restore(readerName: reader)
            }
        }
    }

    private func announce(_ text: String) {
        let element: Any = window.map { $0 as Any } ?? NSApplication.shared
        NSAccessibility.post(element: element, notification: .announcementRequested, userInfo: [
            .announcement: text,
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    // MARK: Session streams

    func handle(_ event: SessionEvent) {
        switch event {
        case .state(.connecting):
            phase = .connecting
            folderShare.sessionPhaseDidChange(connected: false)
        case .state(.connected):
            phase = .connected
            folderShare.sessionPhaseDidChange(connected: true)
            connectedAt = .now
            session.send(.capsLock(NSEvent.modifierFlags.contains(.capsLock)))
            if reconnect != nil { announce(String(localized: "Reconnected to \(title)")) }
            restoreCarryOver()
            scheduleGuestResize()
        case .state(.disconnected(let failure)):
            resizeTask?.cancel()
            displays?.stop()
            folderShare.sessionPhaseDidChange(connected: false)
            sessionEnded(failure)
        case .state(.idle):
            break
        case .mouseMode(let mode):
            clientMouseMode = mode.contains(.client)
            displays?.setMouseMode(clientMouseMode)
        case .displayChannels(let channels):
            displays?.expectChannels(channels)
            scheduleGuestResize()
        case .monitorResizeAuthorization(let authorization):
            displays?.setMainAuthorization(authorization)
            scheduleGuestResize()
        case .displayMonitorConfiguration(let channel, let supported):
            displays?.setMonitorConfigurationSupport(channel: channel, supported: supported)
            scheduleGuestResize()
        case .agentConnected(let connected):
            resizeTask?.cancel()
            agentResizeEpoch &+= 1
            displays?.agentLifecycleObserved()
            agentConnected = connected
            if connected { scheduleGuestResize() }
        case .usbSlots(let count):
            usb.setSlotCount(count)
        case .smartcardAvailable(let available):
            smartcard.setChannelAvailable(available)
        case .clipboardAvailable(let available):
            clipboardAvailable = available
            clipboard.setAvailable(available)
        case .guestName(let name):
            if profile.title?.isEmpty ?? true { title = name }
        }
    }

    func handle(_ event: DisplayEvent) {
        defer { if case .update = event { session.displayCredit.consumed() } }
        displays?.handle(event, channel: 0)
        // Topology, authorization, surface and monitor-configuration changes retire the
        // previous intent. Re-arm instead of only cancelling: an event that raced the
        // debounce window must not silently drop the resize (the startup resize and the
        // frame after a resolution change were lost this way).
        if case .update = event { return }
        scheduleGuestResize()
    }

    func handle(_ event: SecondaryDisplayEvent) {
        let id = event.display
        defer {
            if case .update = event.event, Int(id) >= 1, Int(id) <= session.secondaryDisplayCredits.count {
                session.secondaryDisplayCredits[Int(id) - 1].consumed()
            }
        }
        displays?.handle(event.event, channel: id)
        if case .update = event.event { return }
        scheduleGuestResize()
    }

    private func handle(_ event: CursorEvent) { displays?.handle(event) }

    // MARK: Actions

    /// Applies the ⌘C/⌘V→Ctrl editing mapping to the live display views immediately.
    /// The Settings value remains the General default for new sessions; this lets a user
    /// turn the Mac-style paste shortcut on without reconnecting.
    func setCommandEditingMapping(_ enabled: Bool) {
        settings.mapCommandEditingToControl = enabled
        for view in displays?.allViews ?? [] {
            view.mapsCommandEditingToControl = enabled
        }
        displayView?.mapsCommandEditingToControl = enabled
    }

    /// Revokes and re-offers the clipboard once without changing the session's preference.
    /// Useful after a guest agent reconnection or a stale offer that left paste unresponsive.
    func refreshClipboardSharing() async {
        guard clipboardSharing.isEnabled else { return }
        clipboardSharing.isEnabled = false
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        clipboardSharing.isEnabled = true
    }

    func sendCtrlAltDelete() {
        // Dropped by the inputs channel before it is up, but keep the toolbar/menu action a
        // real no-op when the session is not connected.
        guard phase == .connected else { return }
        for (code, down) in Keymap.ctrlAltDelete {
            session.send(down ? .keyDown(code) : .keyUp(code))
        }
    }

    /// Availability snapshot for the toolbar quick actions. Reads only observable session
    /// state so the menu updates when the connection or the guest agent changes.
    var quickActionsState: SessionQuickActionsState {
        SessionQuickActionsState(connected: phase == .connected,
                                 agentConnected: agentConnected,
                                 isFullScreen: window?.styleMask.contains(.fullScreen) ?? false)
    }

    /// Runs one toolbar quick action, enforcing the same preconditions the menu displays so a
    /// stale invocation from a disconnected session is a safe no-op.
    func perform(_ action: SessionQuickAction) {
        guard quickActionsState.isEnabled(action) else { return }
        switch action {
        case .releaseMouseKeyboard:
            // Global panic action: same contract as Session ▸ Release Mouse & Keyboard.
            SessionWindowManager.shared.releaseAllCaptures()
        case .resizeGuestToWindow:
            resizeGuestToWindow()
        case .toggleFullScreen:
            toggleFullscreen()
        case .sendCtrlAltDelete:
            sendCtrlAltDelete()
        }
    }

    /// Whether any display of this session currently holds the Mac pointer captured.
    var hasCapturedPointer: Bool {
        displays?.allViews.contains(where: { $0.isPointerLocked }) ?? false
    }

    func releaseCursor() {
        for view in displays?.allViews ?? [] {
            view.releasePointerLock()
            view.releaseAllInput()
        }
    }

    func toggleFullscreen() {
        window?.toggleFullScreen(nil)
    }

    // MARK: RemoteDisplayViewDelegate

    func displayView(_ view: RemoteDisplayView, send event: InputEvent) {
        guard phase == .connected, view.acceptsGuestInput else { return }
        session.send(event)
    }

    func displayView(_ view: RemoteDisplayView, perform action: HotkeyAction) {
        switch action {
        case .toggleFullscreen: view.window?.toggleFullScreen(nil)
        case .releaseCursor: view.releasePointerLock(); view.releaseAllInput()
        case .secureAttention: sendCtrlAltDelete()
        }
    }

    func displayView(_ view: RemoteDisplayView, didResizeTo pixelSize: CGSize) {
        scheduleGuestResize(view: view)
    }

    func displayView(_ view: RemoteDisplayView, didDropFiles urls: [URL]) {
        guard phase == .connected else { return }
        files.send(urls)
    }

    // MARK: Window / guest size

    /// Result of one resize attempt, so callers can tell a local skip from an admission
    /// refusal without blaming the guest for a no-op (QA3-05).
    enum GuestResizeAttempt: Equatable {
        /// Prepared, authorized and accepted by the main channel for the current agent.
        case queued
        /// Nothing was sent: no agent/authorization/geometry, or the guest already matches.
        case skipped
        /// A request was attempted and the main channel refused admission.
        case rejected
    }

    /// Session ▸ Resize Guest to Window: one explicit fallback request for the display of
    /// the key session window (primary head or a secondary head window). Harmless without
    /// vdagent; only a request the main channel actually refused is announced as a failure.
    func resizeGuestToWindow() {
        resizeGuestToWindow(view: displayView(forKeyWindow: NSApp.keyWindow))
    }

    /// The display view of a session window: the primary head for the session window,
    /// the matching head for a secondary head window, and the primary head as a fallback
    /// for any other/no key window. Split out for hosted target-selection tests.
    func displayView(forKeyWindow keyWindow: NSWindow?) -> RemoteDisplayView? {
        guard let keyWindow else { return displayView }
        if let window, keyWindow === window { return displayView }
        if let head = displays?.windows.values.first(where: { $0.window === keyWindow }) {
            return head.view
        }
        return displayView
    }

    /// One-shot fallback for a specific head view. Exposed for hosted tests of the target
    /// and attempt classification; the menu goes through ``resizeGuestToWindow()``.
    func resizeGuestToWindow(view: RemoteDisplayView?) {
        guard GuestResizePolicy.allowsManual(isConnected: phase == .connected, agentConnected: agentConnected),
              let view else {
            announce(String(localized: "The display can’t be resized until the guest is connected and its agent is running."))
            return
        }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            guard let self else { return }
            let attempt = await self.performResizeToWindow(view: view)
            // A local skip (nothing prepared or already matching) is not a guest refusal.
            guard !Task.isCancelled, attempt == .rejected else { return }
            self.announce(String(localized: "The guest didn’t accept a display resize. Try again when it finishes starting."))
        }
    }

    /// Performs one manual attempt for a head, bypassing automatic coalescing.
    func performResizeToWindow(view: RemoteDisplayView) async -> GuestResizeAttempt {
        await requestGuestResize(view: view, force: true)
    }

    /// The user changed "Resize the guest to fit the window" or Retina mode while this
    /// session is open: apply it now instead of waiting for the next geometry/agent event.
    func sessionPreferencesDidChange() {
        guard GuestResizePolicy.allowsAutomatic(isConnected: phase == .connected,
                                                agentConnected: agentConnected,
                                                settingEnabled: settings.resizeGuestWithWindow),
              let view = displayView, displays != nil else {
            resizeTask?.cancel()
            return
        }
        resizeTask?.cancel()
        resizeTask = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            _ = await self.requestGuestResize(view: view, force: false)
        }
    }

    /// Debounced (~300 ms) request for the guest to match the window size (needs vdagent).
    /// Every AppKit/drawable trigger goes through here, so duplicates coalesce.
    private func scheduleGuestResize(view resizedView: RemoteDisplayView? = nil) {
        guard GuestResizePolicy.allowsAutomatic(isConnected: phase == .connected,
                                                agentConnected: agentConnected,
                                                settingEnabled: settings.resizeGuestWithWindow),
              let view = resizedView ?? displayView, let displays else { return }
        resizeTask?.cancel()
        displays.retirePendingResize()
        let revision = displays.resizeRevision
        let agentEpoch = agentResizeEpoch
        let delay = resizeDebounce
        resizeTask = Task { [weak self, weak view] in
            do { try await Task.sleep(for: delay) } catch { return }
            guard !Task.isCancelled, let self, let view, self.phase == .connected,
                  self.agentConnected, self.agentResizeEpoch == agentEpoch,
                  self.displays?.resizeRevision == revision else { return }
            _ = await self.requestGuestResize(view: view, force: false)
        }
    }

    /// Geometry, authorization and agent admission for one resize attempt.
    /// - Parameter force: Manual fallback; bypasses the "already matches" and "already
    ///   queued" coalescing that keeps automatic geometry spam away from the agent.
    private func requestGuestResize(view: RemoteDisplayView, force: Bool) async -> GuestResizeAttempt {
        guard let displays, phase == .connected, agentConnected else { return .skipped }
        let scale = view.window?.backingScaleFactor ?? 2
        guard let target = GuestResizeGeometry.target(viewSize: view.bounds.size, backingScale: scale,
                                                      retina: settings.useRetinaResolution),
              let layout = displays.prepareResize(of: view, width: target.width, height: target.height, force: force),
              let authorizations = displays.resizeAuthorizations else { return .skipped }
        guard await resizeRequestPerformer(layout, authorizations) else {
            displays.resizeRequestRejected(layout)
            log.debug("guest resize refused by the main channel")
            return .rejected
        }
        displays.markResizeRequestQueued(layout)
        log.debug("guest resize queued: \(target.width, privacy: .public)x\(target.height, privacy: .public)")
        return .queued
    }

    /// Sizes the window to the guest (1 guest pixel = 1 point, or 1 pixel in Retina mode)
    /// unless it is fullscreen or the guest follows the window size instead.
    func adjustWindow(toGuestWidth width: Int, height: Int) {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        // After a reconnect the window keeps the size the user had.
        guard reconnect == nil else { return }
        guard !settings.resizeGuestWithWindow || !agentConnected else { return }
        let scale = settings.useRetinaResolution ? window.backingScaleFactor : 1
        var content = NSSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale)
        if let screen = window.screen?.visibleFrame.size {
            let fit = min(1, min(screen.width / content.width, (screen.height - 60) / content.height))
            content = NSSize(width: content.width * fit, height: content.height * fit)
        }
        window.setContentSize(content)
    }
}
