import Foundation
import SpiceKit
import Testing
@testable import SpiceClient

/// Hosted tests for folder sharing: the controller state machine (with a fake session, a
/// fake folder picker and a fake security-scope ledger) and the toolbar/menu presentation
/// contract. No guest, network connection or NSOpenPanel is involved.
@MainActor
struct FolderShareControllerTests {
    // MARK: Initial state

    @Test func noFolderFollowsTheChannelState() async throws {
        let session = FakeFolderSession(availability: true, state: .waitingForGuest)
        let controller = makeController(session: session)
        defer { controller.stop() }
        controller.start()

        try await waitUntil { controller.state == .waitingForGuest }
        #expect(controller.selectedFolder == nil)
        #expect(controller.channelAvailable)
        #expect(controller.allowGuestWrite == false, "Guest writes must default to off")

        await session.emit(.state(.ready))
        try await waitUntil { controller.state == .ready }

        let menu = menuState(controller, connected: true)
        #expect(menu.statusText == "Stopped")
        #expect(menu.canChooseFolder)
        #expect(menu.hasFolder == false)
        #expect(menu.isEnabled)
    }

    @Test func startSubscribesOnce() async throws {
        let session = FakeFolderSession()
        let controller = makeController(session: session)
        defer { controller.stop() }
        controller.start()
        controller.start()
        try await waitUntil { await session.queryCounts().availability == 1 }
        // A single consumer is what keeps the event stream deterministic.
        let queries = await session.queryCounts()
        #expect(queries.availability == 1)
        await session.emit(.clientCount(2))
        try await waitUntil { controller.clientCount == 2 }
    }

    @Test func unavailableDisablesTheMenu() async throws {
        let session = FakeFolderSession(availability: false, state: .unavailable)
        let controller = makeController(session: session)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .unavailable }
        #expect(!controller.channelAvailable)

        let menu = menuState(controller, connected: true)
        #expect(menu.statusText == "Folder sharing unavailable")
        #expect(!menu.canChooseFolder)
        #expect(!menu.isEnabled)
        #expect(menu.availabilityNote?.contains("Spice Enhancements") == true)

        let disconnected = menuState(controller, connected: false)
        #expect(disconnected.statusText == "Not connected")
        #expect(!disconnected.isEnabled)
    }

    // MARK: Choose / serve / stop

    @Test func chooseFolderServesReadOnlyAndHoldsTheScope() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Documents")
        let controller = makeController(session: session, access: access, panel: folder)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }

        await controller.chooseFolder()

        #expect(controller.selectedFolder == canonical(folder))
        #expect(controller.folderName == "Documents")
        #expect(controller.state == .folderSelected)
        #expect(controller.allowGuestWrite == false)
        let calls = await session.setCallsSnapshot()
        #expect(calls.count == 1)
        #expect(calls.first?.url == canonical(folder))
        #expect(calls.first?.policy == SharedFolderPolicy.readOnly)
        #expect(access.started == [canonical(folder)])
        #expect(access.stopped.isEmpty, "The scope must stay held while the folder is shared")

        let menu = menuState(controller, connected: true)
        #expect(menu.statusText == "Shared: Documents")
        #expect(menu.canStopSharing && menu.canToggleGuestWrite)
        #expect(menu.policyNote?.contains("read") == true)
    }

    @Test func cancelledPickerChangesNothing() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let controller = makeController(session: session, access: access, panel: nil)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }

        await controller.chooseFolder()
        #expect(controller.selectedFolder == nil)
        #expect(await session.setCallsSnapshot().isEmpty)
        #expect(access.started.isEmpty)
    }

    @Test func invalidFolderReleasesTheScopeAndKeepsTheError() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/NotAFolder")
        let controller = makeController(session: session, access: access, panel: folder, validates: false)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }

        await controller.chooseFolder()
        #expect(controller.selectedFolder == nil)
        #expect(controller.errorMessage != nil)
        #expect(await session.setCallsSnapshot().isEmpty)
        #expect(access.started == [canonical(folder)])
        #expect(access.stopped == [canonical(folder)], "A rejected folder must not keep its scope")
    }

    @Test func stopSharingClearsAndReleasesExactlyOnce() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Shared")
        let controller = makeController(session: session, access: access, panel: folder)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }
        await controller.chooseFolder()

        await controller.stopSharing()
        #expect(controller.selectedFolder == nil)
        #expect(controller.state == .ready)
        #expect(await session.clearCount() == 1)
        #expect(access.stopped == [canonical(folder)])

        // A second stop is a no-op; the scope cannot be released twice.
        await controller.stopSharing()
        controller.stop()
        #expect(await session.clearCount() == 1)
        #expect(access.stopped == [canonical(folder)])
    }

    @Test func changingTheFolderReleasesThePreviousScope() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let first = URL(fileURLWithPath: "/private/tmp/folder-share-tests/First")
        let second = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Second")
        var next: URL? = first
        let controller = makeController(session: session, access: access, choose: { _ in next })
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }

        await controller.chooseFolder()
        next = second
        await controller.chooseFolder()

        #expect(controller.selectedFolder == canonical(second))
        #expect(access.started == [canonical(first), canonical(second)])
        #expect(access.stopped == [canonical(first)])
        #expect(await session.setCallsSnapshot().last?.url == canonical(second))
    }

    // MARK: Guest writes

    @Test func enablingWritesReappliesThePolicyAfterConfirmation() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Writable")
        let controller = makeController(session: session, access: access, panel: folder)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }
        await controller.chooseFolder()

        await controller.setAllowGuestWrite(true)
        #expect(controller.allowGuestWrite)
        let expected = SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true)
        #expect(await session.setCallsSnapshot().last?.policy == expected,
                "Guest writes include overwriting existing files, which the confirmation warns about")
        #expect(controller.currentPolicy == expected)
        #expect(menuState(controller, connected: true).policyNote?.contains("delete") == true)

        await controller.toggleWrite()
        #expect(!controller.allowGuestWrite)
        #expect(await session.setCallsSnapshot().last?.policy == SharedFolderPolicy.readOnly)
    }

    @Test func declinedConfirmationKeepsReadOnly() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/KeepReadOnly")
        let controller = makeController(session: session, access: access, panel: folder, confirmWrite: false)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }
        await controller.chooseFolder()
        let callsBefore = await session.setCallsSnapshot().count

        await controller.setAllowGuestWrite(true)
        #expect(!controller.allowGuestWrite)
        #expect(await session.setCallsSnapshot().count == callsBefore,
                "Refusing the confirmation must not change the policy")
        #expect(await session.setCallsSnapshot().last?.policy == SharedFolderPolicy.readOnly)
    }

    @Test func writeChoiceIsRememberedBeforeAFolderIsChosen() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Later")
        let controller = makeController(session: session, access: access, panel: folder)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .ready }

        await controller.setAllowGuestWrite(true)
        #expect(controller.allowGuestWrite)
        #expect(await session.setCallsSnapshot().isEmpty)

        await controller.chooseFolder()
        #expect(await session.setCallsSnapshot().last?.policy
                == SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true))
    }

    // MARK: Retry when the channel links later

    @Test func selectionIsRetriedWhenTheChannelBecomesAvailable() async throws {
        let session = FakeFolderSession(availability: false, state: .unavailable)
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Pending")
        let controller = makeController(session: session, access: access, panel: folder)
        defer { controller.stop() }
        controller.start()
        try await waitUntil { controller.state == .unavailable }

        await controller.chooseFolder()
        // The channel is not linked yet: the folder is kept for a retry.
        #expect(controller.selectedFolder == canonical(folder))
        #expect(controller.state == .unavailable)
        #expect(await session.setCallsSnapshot().count == 1)
        #expect(access.stopped.isEmpty)

        await session.setAvailability(true)
        await session.emit(.availability(true))
        await session.emit(.state(.waitingForGuest))
        try await waitUntil { controller.state == .folderSelected }
        #expect(await session.setCallsSnapshot().count >= 2)
        #expect(access.stopped.isEmpty, "The retained selection must keep its scope")
    }

    // MARK: Reconnect handoff

    @Test func reconnectHandoffKeepsTheScopeAndPolicy() async throws {
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Reconnect")
        let firstSession = FakeFolderSession()
        let first = makeController(session: firstSession, access: access, panel: folder)
        first.start()
        try await waitUntil { first.state == .ready }
        await first.chooseFolder()
        await first.setAllowGuestWrite(true)
        #expect(first.allowGuestWrite)

        let handoff = try #require(first.handOffForReconnect())
        #expect(handoff.url == canonical(folder))
        #expect(handoff.name == "Reconnect")
        #expect(handoff.allowGuestWrite)
        #expect(handoff.securityScoped)
        first.stop()
        #expect(access.stopped.isEmpty, "The scope is transferred, not released")

        let secondSession = FakeFolderSession()
        let second = makeController(session: secondSession, access: access, handoff: handoff)
        second.start()
        try await waitUntil { second.selectedFolder != nil }
        try await waitUntil { second.state == .folderSelected }
        #expect(second.folderName == "Reconnect")
        #expect(second.allowGuestWrite)
        #expect(await secondSession.setCallsSnapshot().last?.policy
                == SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true))
        #expect(access.stopped.isEmpty)

        second.stop()
        try await waitUntil { access.stopped == [canonical(folder)] }
        #expect(access.stopped == [canonical(folder)])
    }

    @Test func noHandoffWithoutAFolder() {
        let controller = makeController(session: FakeFolderSession())
        defer { controller.stop() }
        #expect(controller.handOffForReconnect() == nil)
    }

    // MARK: Session end

    /// The session-end event must not release the scope: the reconnect decision
    /// happens after the old session's events finish, so the replacement controller
    /// still needs to adopt it. The terminal path releases exactly once.
    @Test func sessionCloseHoldsTheScopeUntilTheEndIsFinal() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/Closing")
        let controller = makeController(session: session, access: access, panel: folder)
        controller.start()
        try await waitUntil { controller.state == .ready }
        await controller.chooseFolder()
        let callsBefore = await session.setCallsSnapshot().count

        await session.emit(.state(.closed))
        try await waitUntil { controller.state == .closed }
        #expect(controller.selectedFolder == canonical(folder),
                "the end-of-session hold keeps the selection for a reconnect handoff")
        #expect(access.stopped.isEmpty, "closing the session alone must not release the scope")
        #expect(await session.setCallsSnapshot().count == callsBefore, "Closing must not re-apply the folder")

        controller.releaseAfterSessionEnd()
        try await waitUntil { access.stopped == [canonical(folder)] }
        #expect(controller.selectedFolder == nil)
        #expect(await session.clearCount() == 1)

        // The window-close stop path must not release the same scope again.
        controller.stop()
        #expect(await session.clearCount() == 1)
        #expect(access.stopped == [canonical(folder)])
    }

    /// Regression for the automatic-reconnect order: the folder-sharing stream ends
    /// (and used to release the scope) before the reconnect delay elapses, so the
    /// handoff must survive the session-less hold.
    @Test func reconnectHandoffWorksAfterTheSessionClosedEvent() async throws {
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/HandoffAfterClose")
        let firstSession = FakeFolderSession()
        let first = makeController(session: firstSession, access: access, panel: folder)
        first.start()
        try await waitUntil { first.state == .ready }
        await first.chooseFolder()
        await first.setAllowGuestWrite(true)

        await firstSession.emit(.state(.closed))
        try await waitUntil { first.state == .closed }
        #expect(access.stopped.isEmpty)

        let handoff = try #require(first.handOffForReconnect())
        #expect(handoff.url == canonical(folder))
        #expect(handoff.allowGuestWrite)
        #expect(handoff.securityScoped)
        first.stop()
        #expect(access.stopped.isEmpty, "the transferred scope is not released")

        let secondSession = FakeFolderSession()
        let second = makeController(session: secondSession, access: access, handoff: handoff)
        second.start()
        try await waitUntil { second.selectedFolder != nil }
        try await waitUntil { second.state == .folderSelected }
        #expect(await secondSession.setCallsSnapshot().last?.policy
                == SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true))
        second.stop()
        try await waitUntil { access.stopped == [canonical(folder)] }
    }

    @Test func eventsAfterStopAreIgnored() async throws {
        let session = FakeFolderSession()
        let access = ScopeLedger()
        let folder = URL(fileURLWithPath: "/private/tmp/folder-share-tests/AfterStop")
        let controller = makeController(session: session, access: access, panel: folder)
        controller.start()
        try await waitUntil { controller.state == .ready }
        await controller.chooseFolder()
        await controller.stopSharing()
        controller.stop()

        await session.emit(.state(.ready))
        await session.emit(.clientCount(4))
        await Task.yield()
        #expect(controller.state == .closed)
        #expect(controller.clientCount == 0)
        #expect(controller.selectedFolder == nil)
    }

    // MARK: SessionController integration

    @Test func sessionControllerOwnsTheFolderShareController() {
        let controller = SessionController(profile: ConnectionProfile(host: "folder-share.example.invalid"),
                                           settings: isolatedSettings())
        defer { controller.stop() }
        #expect(controller.folderShare.state == .unavailable)
        #expect(!controller.folderShare.channelAvailable)
        controller.handle(.state(.connected))
        #expect(controller.phase == .connected)
    }

    // MARK: Toolbar / menu gating

    @Test func menuStateExplainsUnavailableAndDisconnectedStates() throws {
        let disconnected = FolderShareMenuState(connected: false, state: .unavailable,
                                                channelAvailable: false, hasFolder: false,
                                                folderName: nil, allowGuestWrite: false,
                                                clientCount: 0)
        #expect(!disconnected.isEnabled)
        #expect(!disconnected.canChooseFolder)
        #expect(disconnected.help.contains("Connect"))
        #expect(disconnected.availabilityNote?.contains("Connect") == true)

        let unavailable = FolderShareMenuState(connected: true, state: .unavailable,
                                               channelAvailable: false, hasFolder: false,
                                               folderName: nil, allowGuestWrite: false,
                                               clientCount: 0)
        #expect(!unavailable.isEnabled)
        #expect(unavailable.statusText == "Folder sharing unavailable")
        #expect(unavailable.help.contains("spice-webdavd"))

        let waiting = FolderShareMenuState(connected: true, state: .waitingForGuest,
                                           channelAvailable: true, hasFolder: false,
                                           folderName: nil, allowGuestWrite: false,
                                           clientCount: 0)
        #expect(waiting.isEnabled)
        #expect(waiting.statusText == "Waiting for spice-webdavd in the guest")
        #expect(waiting.canChooseFolder)

        // A selected folder is kept while the channel is unavailable (for a
        // reconnect handoff), but the menu must not claim it is currently shared.
        let heldFolder = FolderShareMenuState(connected: true, state: .unavailable,
                                              channelAvailable: false, hasFolder: true,
                                              folderName: "Reports", allowGuestWrite: false,
                                              clientCount: 0)
        #expect(heldFolder.statusText == "Folder sharing unavailable")
        #expect(heldFolder.availabilityNote != nil)
        #expect(heldFolder.canStopSharing)
    }

    @Test func menuStateShowsSharedFolderPolicyAndConnections() throws {
        let shared = FolderShareMenuState(connected: true, state: .folderSelected,
                                          channelAvailable: true, hasFolder: true,
                                          folderName: "Reports", allowGuestWrite: false,
                                          clientCount: 2)
        #expect(shared.statusText == "Shared: Reports")
        #expect(shared.symbol == "folder.fill")
        #expect(shared.policyNote?.contains("read") == true)
        #expect(try #require(shared.guestConnectionsText).contains("2"))

        let writable = FolderShareMenuState(connected: true, state: .folderSelected,
                                            channelAvailable: true, hasFolder: true,
                                            folderName: "Reports", allowGuestWrite: true,
                                            clientCount: 0)
        #expect(writable.policyNote?.contains("overwrite and delete") == true)
        #expect(writable.guestConnectionsText == nil)
        #expect(writable.help.contains("guest writes"))
    }

    // MARK: Helpers

    private func menuState(_ controller: FolderShareController, connected: Bool) -> FolderShareMenuState {
        FolderShareMenuState(connected: connected, state: controller.state,
                             channelAvailable: controller.channelAvailable,
                             hasFolder: controller.selectedFolder != nil,
                             folderName: controller.folderName,
                             allowGuestWrite: controller.allowGuestWrite,
                             clientCount: controller.clientCount)
    }

    private func canonical(_ url: URL) -> URL {
        url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func makeController(session: FakeFolderSession,
                                access: ScopeLedger = ScopeLedger(),
                                panel: URL? = nil,
                                validates: Bool = true,
                                confirmWrite: Bool = true,
                                handoff: FolderShareController.Handoff? = nil) -> FolderShareController {
        makeController(session: session, access: access, choose: { _ in panel },
                       validates: validates, confirmWrite: confirmWrite, handoff: handoff)
    }

    private func makeController(session: FakeFolderSession,
                                access: ScopeLedger,
                                choose: @escaping @MainActor (Bool) -> URL?,
                                validates: Bool = true,
                                confirmWrite: Bool = true,
                                handoff: FolderShareController.Handoff? = nil) -> FolderShareController {
        FolderShareController(session: session, environment: .init(
            chooseDirectory: choose,
            startAccess: { access.start($0) },
            stopAccess: { access.stop($0) },
            validateDirectory: { _ in validates },
            confirmGuestWrite: { _ in confirmWrite }), handoff: handoff)
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async throws {
        for _ in 0..<20_000 {
            if await condition() { return }
            await Task.yield()
        }
        throw WaitTimeout()
    }

    private struct WaitTimeout: Error {}

    private func isolatedSettings() -> AppSettings {
        let suite = "folder-share-tests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return AppSettings(defaults: defaults, persistChanges: false)
    }
}

/// Records security-scope start/stop calls. MainActor because the controller calls it there.
@MainActor
private final class ScopeLedger {
    var started: [URL] = []
    var stopped: [URL] = []
    var allows = true

    func start(_ url: URL) -> Bool {
        started.append(url)
        return allows
    }

    func stop(_ url: URL) {
        stopped.append(url)
    }
}

/// A scripted stand-in for the session's folder-sharing surface. Actor-isolated so the
/// Sendable session protocol conformance is real; the tests await every interaction.
private actor FakeFolderSession: FolderSharingSession {
    struct SetCall: Sendable, Equatable {
        var url: URL
        var policy: SharedFolderPolicy
    }

    nonisolated let folderSharingEvents: AsyncStream<FolderSharingEvent>
    private let events: AsyncStream<FolderSharingEvent>.Continuation
    private var availability: Bool
    private var sessionState: FolderSharingState
    private var setResult: Bool?
    private var setCalls: [SetCall] = []
    private var clearCalls = 0
    private var availabilityQueries = 0
    private var stateQueries = 0

    init(availability: Bool = true, state: FolderSharingState = .ready) {
        let (stream, continuation) = AsyncStream<FolderSharingEvent>.makeStream()
        folderSharingEvents = stream
        events = continuation
        self.availability = availability
        self.sessionState = state
    }

    func emit(_ event: FolderSharingEvent) { events.yield(event) }
    func setAvailability(_ value: Bool) { availability = value }
    func setSessionState(_ value: FolderSharingState) { sessionState = value }
    func setSetResult(_ value: Bool?) { setResult = value }
    func setCallsSnapshot() -> [SetCall] { setCalls }
    func clearCount() -> Int { clearCalls }
    func queryCounts() -> (availability: Int, state: Int) { (availabilityQueries, stateQueries) }

    func folderSharingAvailability() -> Bool {
        availabilityQueries += 1
        return availability
    }

    func folderSharingState() -> FolderSharingState {
        stateQueries += 1
        return sessionState
    }

    func setSharedFolder(_ root: URL, policy: SharedFolderPolicy) -> Bool {
        setCalls.append(SetCall(url: root, policy: policy))
        return setResult ?? availability
    }

    func clearSharedFolder() {
        clearCalls += 1
    }
}
