import AppKit
import Observation
import SpiceKit
import os

/// The folder-sharing surface of a session, so hosted tests can use a fake instead of a
/// network connection. ``SpiceSession`` conforms to it; the app never needs another one.
protocol FolderSharingSession: Sendable {
    var folderSharingEvents: AsyncStream<FolderSharingEvent> { get }
    func folderSharingAvailability() async -> Bool
    func folderSharingState() async -> FolderSharingState
    @discardableResult func setSharedFolder(_ root: URL, policy: SharedFolderPolicy) async -> Bool
    func clearSharedFolder() async
}

extension SpiceSession: FolderSharingSession {}

/// Folder sharing over the SPICE webdav channel for one session (AGENTS.md §7f).
///
/// The session serves the folder; this controller owns the user's choice, the
/// `NSOpenPanel`, the security-scoped access and the read-only/write policy. The permission
/// is session-only: no bookmark is created and no path is persisted, so a new app launch
/// must choose the folder again. A reconnect inside the same app hands the held scope to
/// the replacement controller and re-shares the folder (``handOffForReconnect()``).
@MainActor
@Observable
final class FolderShareController {
    /// User-visible sharing state, derived from the session's channel state and whether a
    /// folder is selected (see `refreshState()`).
    enum State: Equatable, Sendable {
        /// The server did not offer a webdav channel, or it stopped.
        case unavailable
        /// The channel is linked but the guest's `spice-webdavd` has not opened the port.
        case waitingForGuest
        /// The channel is open; choose a folder to serve.
        case ready
        /// A folder is selected: the guest can reach it while the channel is open.
        case folderSelected
        /// The session ended.
        case closed
    }

    /// The scope and policy handed to a replacement controller when this session reconnects.
    struct Handoff: Equatable, Sendable {
        var url: URL
        var name: String
        var allowGuestWrite: Bool
        /// The old controller transferred its `startAccessingSecurityScopedResource`
        /// ownership: the replacement must not call `start` or `stop` for it again.
        var securityScoped: Bool
    }

    struct Environment {
        /// Result of the folder picker. The live environment runs `NSOpenPanel`; hosted
        /// tests inject a fixed URL (or nil).
        var chooseDirectory: @MainActor (_ allowGuestWrite: Bool) -> URL?
        var startAccess: @MainActor (URL) -> Bool
        var stopAccess: @MainActor (URL) -> Void
        /// True for an existing, readable directory.
        var validateDirectory: @MainActor (URL) -> Bool
        /// Confirmation before guest writes are allowed. Return false to keep read-only.
        var confirmGuestWrite: @MainActor (_ folderName: String) -> Bool

        static let live = Environment(
            chooseDirectory: { allowGuestWrite in
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.allowsMultipleSelection = false
                panel.canCreateDirectories = false
                panel.prompt = String(localized: "Share")
                panel.message = allowGuestWrite
                    ? String(localized: "Choose a folder to share. The virtual machine can read, create, overwrite and delete files in it while sharing is on.")
                    : String(localized: "Choose a folder to share. The virtual machine can read it while sharing is on; guest writes stay off until you allow them.")
                guard panel.runModal() == .OK, let url = panel.url else { return nil }
                return url
            },
            startAccess: { $0.startAccessingSecurityScopedResource() },
            stopAccess: { $0.stopAccessingSecurityScopedResource() },
            validateDirectory: { url in
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                      isDirectory.boolValue,
                      FileManager.default.isReadableFile(atPath: url.path) else { return false }
                return true
            },
            confirmGuestWrite: { name in
                let alert = NSAlert()
                alert.messageText = String(localized: "Allow “\(name)” to be changed by the virtual machine?")
                alert.informativeText = String(localized: """
                    While it is shared with guest writes on, the virtual machine can create, \
                    overwrite and delete files in this folder. The permission lasts until you \
                    stop sharing or close the session, and the app has no access while it is \
                    not running. Only allow this for a folder whose contents you can afford to lose.
                    """)
                alert.alertStyle = .warning
                alert.addButton(withTitle: String(localized: "Allow Guest to Write"))
                alert.addButton(withTitle: String(localized: "Cancel"))
                return alert.runModal() == .alertFirstButtonReturn
            })
    }

    // MARK: Observable state

    private(set) var state: State = .unavailable
    /// The folder chosen for this session, if any. Its security scope is held until
    /// ``stopSharing()``, session end or ``stop()``.
    private(set) var selectedFolder: URL?
    private(set) var folderName: String?
    /// Guest writes are off by default and can only be turned on with a confirmation.
    private(set) var allowGuestWrite = false
    /// Guest HTTP connections the WebDAV engine is currently serving.
    private(set) var clientCount = 0
    /// `true` when the server linked a webdav channel for this session.
    private(set) var channelAvailable = false
    /// Bounded, user-presentable text from a folder-sharing channel failure.
    var errorMessage: String?

    // MARK: Private state

    @ObservationIgnored private let session: any FolderSharingSession
    @ObservationIgnored private let environment: Environment
    @ObservationIgnored private let log = Logger(subsystem: "com.pawelwiecaszek.spiceclient", category: "foldershare")
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    /// Serializes session calls in invocation order: a stop can never clear a folder that
    /// was chosen after it.
    @ObservationIgnored private var operation: Task<Void, Never>?
    /// Guards state updates from a superseded selection; a stale completion must not
    /// resurrect or overwrite a newer choice.
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var scopeHeld = false
    @ObservationIgnored private var appliedRoot: URL?
    @ObservationIgnored private var appliedPolicy: SharedFolderPolicy?
    @ObservationIgnored private var guestReady = false
    @ObservationIgnored private var sessionClosed = false
    @ObservationIgnored private var started = false
    @ObservationIgnored private var stopped = false
    /// Number of events handled, so an initial availability/state snapshot never overwrites
    /// a fresher event that was already delivered.
    @ObservationIgnored private var eventRevision: UInt64 = 0

    init(session: any FolderSharingSession, environment: Environment? = nil,
         handoff: Handoff? = nil) {
        self.session = session
        self.environment = environment ?? .live
        if let handoff {
            selectedFolder = handoff.url
            folderName = handoff.name
            allowGuestWrite = handoff.allowGuestWrite
            scopeHeld = handoff.securityScoped
        }
        refreshState()
    }

    /// Read-only unless the user explicitly allowed guest writes; writes also allow
    /// replacing existing files, which the confirmation text warns about.
    var currentPolicy: SharedFolderPolicy {
        allowGuestWrite
            ? SharedFolderPolicy(allowsGuestWrite: true, allowsOverwrite: true)
            : .readOnly
    }

    var hasFolder: Bool { selectedFolder != nil }
    var canRevealInFinder: Bool { selectedFolder != nil }

    // MARK: Lifecycle

    /// The owning `SessionController` changed phase. The folder events are authoritative for
    /// the channel; a disconnected session simply cannot serve, so its selection is retried
    /// only after a reconnect (which hands it to a fresh controller).
    func sessionPhaseDidChange(connected: Bool) {
        guard !stopped, !sessionClosed, !connected else { return }
        channelAvailable = false
        guestReady = false
        appliedRoot = nil
        appliedPolicy = nil
        refreshState()
    }

    func start() {
        guard !started, !stopped else { return }
        started = true
        let stream = session.folderSharingEvents
        eventTask = Task { [weak self] in
            for await event in stream {
                guard !Task.isCancelled else { return }
                self?.handle(event)
            }
            guard !Task.isCancelled else { return }
            self?.sessionEventsFinished()
        }
        // A linked channel may already have published its state before the stream task
        // runs. The snapshot is only applied when no event arrived first.
        let session = self.session
        Task { [weak self] in
            let availability = await session.folderSharingAvailability()
            let sessionState = await session.folderSharingState()
            guard let self else { return }
            await self.applySnapshot(availability: availability, state: sessionState)
        }
        if selectedFolder != nil {
            Task { [weak self] in await self?.applySelectedFolder() }
        }
    }

    /// The session is going away (window close, reconnect replacement or app quit).
    /// Clears the served root, releases the security scope and marks the state closed.
    func stop() {
        guard !stopped else { return }
        stopped = true
        sessionClosed = true
        generation &+= 1
        eventTask?.cancel()
        eventTask = nil
        let selection = detachSelection()
        if let selection { enqueueClear(selection) }
    }

    /// User action: stop sharing but keep the session usable. The scope is released and
    /// the folder can be chosen again.
    func stopSharing() async {
        guard !stopped, !sessionClosed else { return }
        generation &+= 1
        guard let selection = detachSelection() else { return }
        let clear = enqueueClear(selection)
        await clear.value
    }

    /// Hands the selected folder and its held scope to the controller of a replacement
    /// session (reconnect). Returns nil when nothing was selected, and leaves this
    /// controller owning no scope afterwards. It also works after the session-end
    /// hold in ``holdForReconnect()``: the reconnect decision is made after the old
    /// session's event stream finished, so release must not happen first.
    func handOffForReconnect() -> Handoff? {
        guard !stopped, let url = selectedFolder else { return nil }
        let handoff = Handoff(url: url, name: folderName ?? url.lastPathComponent,
                              allowGuestWrite: allowGuestWrite, securityScoped: scopeHeld)
        stopped = true
        generation &+= 1
        eventTask?.cancel()
        eventTask = nil
        selectedFolder = nil
        folderName = nil
        scopeHeld = false
        appliedRoot = nil
        appliedPolicy = nil
        clientCount = 0
        refreshState()
        log.debug("handed the shared folder to the replacement session")
        return handoff
    }

    // MARK: Choosing a folder

    /// Runs the folder picker, takes the security scope and serves the folder. The folder is
    /// kept (and retried) when the webdav channel has not linked yet.
    func chooseFolder() async {
        guard !stopped, !sessionClosed else { return }
        guard let picked = environment.chooseDirectory(allowGuestWrite) else { return }
        guard !stopped, !sessionClosed else { return }
        // Canonicalize once: the engine rejects a root that is a symlink or not a directory.
        let url = picked.standardizedFileURL.resolvingSymlinksInPath()
        let scoped = environment.startAccess(url)
        guard environment.validateDirectory(url) else {
            if scoped { environment.stopAccess(url) }
            errorMessage = String(localized: "“\(picked.lastPathComponent)” isn’t a folder this app can read.")
            return
        }
        guard !stopped, !sessionClosed else {
            if scoped { environment.stopAccess(url) }
            return
        }
        let previous = selectedFolder.map { (url: $0, scoped: scopeHeld) }
        generation &+= 1
        let identity = generation
        selectedFolder = url
        folderName = url.lastPathComponent
        scopeHeld = scoped
        appliedRoot = nil
        appliedPolicy = nil
        errorMessage = nil
        refreshState()
        log.debug("folder selected (security scope: \(scoped, privacy: .public))")
        await performApply(folder: url, policy: currentPolicy, previous: previous, identity: identity)
    }

    func revealInFinder() {
        guard let selectedFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([selectedFolder])
    }

    // MARK: Guest writes

    /// Applies a new write policy to the selected folder. Enabling writes needs either a
    /// fresh user confirmation (`confirmed: false` asks for one) or an explicit confirmation
    /// from the caller.
    func setAllowGuestWrite(_ enabled: Bool, confirmed: Bool = false) async {
        guard !stopped, !sessionClosed, enabled != allowGuestWrite else { return }
        if enabled, !confirmed,
           !environment.confirmGuestWrite(folderName ?? String(localized: "this folder")) {
            return
        }
        generation &+= 1
        allowGuestWrite = enabled
        guard selectedFolder != nil else { return }
        await applySelectedFolder()
    }

    /// The toolbar/menu switch: flips the policy with the same confirmation rule.
    func toggleWrite() async {
        await setAllowGuestWrite(!allowGuestWrite)
    }

    // MARK: Session events

    private func handle(_ event: FolderSharingEvent) {
        guard !stopped else { return }
        eventRevision &+= 1
        switch event {
        case .availability(let available):
            channelAvailable = available
            if !available {
                appliedRoot = nil
                appliedPolicy = nil
            }
            refreshState()
            if available { retrySelectedFolderIfNeeded() }
        case .state(let sessionState):
            switch sessionState {
            case .unavailable:
                channelAvailable = false
                guestReady = false
                appliedRoot = nil
                appliedPolicy = nil
                refreshState()
            case .waitingForGuest:
                channelAvailable = true
                guestReady = false
                refreshState()
                retrySelectedFolderIfNeeded()
            case .ready:
                channelAvailable = true
                guestReady = true
                refreshState()
                retrySelectedFolderIfNeeded()
            case .closed:
                holdForReconnect()
            }
        case .clientCount(let count):
            clientCount = max(0, count)
        case .error(let message):
            errorMessage = message
        }
    }

    /// Initial snapshot from the session actor when no event arrived first. Events are
    /// authoritative afterwards.
    private func applySnapshot(availability: Bool, state sessionState: FolderSharingState) async {
        guard !stopped, !sessionClosed, eventRevision == 0 else { return }
        switch sessionState {
        case .closed:
            holdForReconnect()
        case .unavailable:
            channelAvailable = false
            guestReady = false
        case .waitingForGuest:
            channelAvailable = availability
            guestReady = false
        case .ready:
            channelAvailable = availability
            guestReady = true
        }
        refreshState()
        if selectedFolder != nil { await applySelectedFolder() }
    }

    private func sessionEventsFinished() {
        guard !stopped, !sessionClosed else { return }
        holdForReconnect()
    }

    /// The session ended. Stop listening but keep the selection and its security
    /// scope: an automatic reconnect replaces this controller and adopts the scope
    /// (``handOffForReconnect()``), so releasing here would silently drop the folder.
    /// The owner calls ``releaseAfterSessionEnd()`` when no replacement will take it.
    private func holdForReconnect() {
        guard !sessionClosed else { return }
        sessionClosed = true
        generation &+= 1
        eventTask?.cancel()
        eventTask = nil
        refreshState()
        log.debug("session ended; folder kept for a possible reconnect")
    }

    /// The session is over for good (ended, reconnect cancelled or refused): release
    /// the security scope and forget the folder. Idempotent.
    func releaseAfterSessionEnd() {
        guard !stopped else { return }
        stopped = true
        sessionClosed = true
        generation &+= 1
        eventTask?.cancel()
        eventTask = nil
        if let selection = detachSelection() { enqueueClear(selection) }
        log.debug("session ended; folder sharing released")
    }

    // MARK: Applying the selection

    private func retrySelectedFolderIfNeeded() {
        guard !stopped, !sessionClosed, channelAvailable, let folder = selectedFolder else { return }
        guard appliedRoot != folder || appliedPolicy != currentPolicy else { return }
        Task { [weak self] in await self?.applySelectedFolder() }
    }

    private func applySelectedFolder() async {
        guard !stopped, !sessionClosed, let folder = selectedFolder else { return }
        let policy = currentPolicy
        guard appliedRoot != folder || appliedPolicy != policy else { return }
        generation &+= 1
        let identity = generation
        await performApply(folder: folder, policy: policy, identity: identity)
    }

    /// One serialized `setSharedFolder` call. `previous` is the scope replaced by a new
    /// selection; it is released once the new root has been applied.
    private func performApply(folder: URL, policy: SharedFolderPolicy,
                              previous: (url: URL, scoped: Bool)? = nil,
                              identity: UInt64) async {
        let session = self.session
        let environment = self.environment
        let task = enqueue {
            let applied = await session.setSharedFolder(folder, policy: policy)
            if let previous, previous.scoped { environment.stopAccess(previous.url) }
            guard !self.stopped, !self.sessionClosed,
                  self.generation == identity,
                  self.selectedFolder == folder,
                  self.currentPolicy == policy else { return }
            if applied {
                self.appliedRoot = folder
                self.appliedPolicy = policy
                self.errorMessage = nil
                self.log.debug("shared folder applied to the session")
            }
            self.refreshState()
        }
        await task.value
    }

    // MARK: Scope / state bookkeeping

    /// Clears the selected folder synchronously and returns the scope this controller is
    /// responsible for releasing. A stale completion can therefore never release a newer
    /// selection's scope.
    private func detachSelection() -> (url: URL, scoped: Bool)? {
        let selection = selectedFolder.map { (url: $0, scoped: scopeHeld) }
        selectedFolder = nil
        folderName = nil
        scopeHeld = false
        appliedRoot = nil
        appliedPolicy = nil
        clientCount = 0
        refreshState()
        return selection
    }

    /// Clears the session's root, then releases the captured scope. Serialized with every
    /// other session call, so it cannot clear a folder chosen later.
    @discardableResult
    private func enqueueClear(_ selection: (url: URL, scoped: Bool)) -> Task<Void, Never> {
        let session = self.session
        let environment = self.environment
        return enqueue {
            await session.clearSharedFolder()
            if selection.scoped { environment.stopAccess(selection.url) }
        }
    }

    private func refreshState() {
        if sessionClosed {
            state = .closed
        } else if !channelAvailable {
            state = .unavailable
        } else if selectedFolder != nil {
            state = .folderSelected
        } else {
            state = guestReady ? .ready : .waitingForGuest
        }
    }

    @discardableResult
    private func enqueue(_ body: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = operation
        let task = Task { @MainActor in
            await previous?.value
            await body()
        }
        operation = task
        return task
    }
}
