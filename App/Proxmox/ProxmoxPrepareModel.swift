import Foundation
import Observation
import SpiceKit

/// State machine behind the "Prepare for SPICE folder sharing" sheet.
///
/// The network and Keychain work stays in ``ProxmoxStore``; this model only owns the sheet's
/// phases, the confirmation gating and the copyable result. Hosted tests inject fake
/// preview/apply closures, so they never touch a real server, the Keychain or a running guest.
@MainActor
@Observable
final class ProxmoxPrepareModel {
    enum Phase: Equatable {
        case loading
        case ready
        case applying
        case done
        case failed(String)
    }

    let vm: ProxmoxVM

    private let loadPreview: @MainActor () async throws -> ProxmoxPreparationPreview
    private let applyPreparation: @MainActor () async throws -> ProxmoxPreparationResult

    private(set) var phase: Phase = .loading
    private(set) var preview: ProxmoxPreparationPreview?
    private(set) var result: ProxmoxPreparationResult?
    /// Set once the first load starts, so SwiftUI's `.task` cannot fetch twice.
    private var hasLoaded = false

    init(vm: ProxmoxVM,
         loadPreview: @escaping @MainActor () async throws -> ProxmoxPreparationPreview,
         applyPreparation: @escaping @MainActor () async throws -> ProxmoxPreparationResult) {
        self.vm = vm
        self.loadPreview = loadPreview
        self.applyPreparation = applyPreparation
    }

    // MARK: Derived state

    var isLoading: Bool { phase == .loading }
    var isApplying: Bool { phase == .applying }
    var isDone: Bool { phase == .done }

    var errorMessage: String? {
        if case .failed(let message) = phase { return message }
        return nil
    }

    /// Only a loaded, not-yet-applied preview with actual changes can be applied. An already
    /// configured VM never offers the button, and a second press while applying is ignored.
    var canApply: Bool {
        phase == .ready && preview?.isAlreadyConfigured == false
    }

    var isAlreadyConfigured: Bool { preview?.isAlreadyConfigured == true }
    var showsRebootWarning: Bool { phase == .ready && preview?.willReboot == true }
    var applyButtonTitle: String? { preview?.applyButtonTitle }
    var confirmationMessage: String? { preview?.confirmationMessage }
    var permissionNote: String? { preview?.permissionNote }
    var statusRows: [ProxmoxPreparationStatusRow] { preview?.statusRows ?? [] }
    var changes: [ProxmoxVMConfigChange] {
        result?.changedSettings ?? preview?.plan.changes ?? []
    }

    var summary: String? { result?.summary }
    var notes: [String] { result?.notes ?? [] }

    /// Guest steps: the final result when available, otherwise the preview's best effort.
    var instructions: GuestFolderSharingInstructions? {
        result?.instructions ?? preview?.instructions
    }

    /// Plain-text guest setup for the Copy All button.
    var copyText: String? { instructions?.copyText }

    // MARK: Actions

    /// Called from `.task`; a second call after the first one started is a no-op.
    func loadIfNeeded() async {
        guard !hasLoaded else { return }
        hasLoaded = true
        await load()
    }

    /// Reads the configuration and guest OS again. Also used by Retry after a failure.
    func load() async {
        phase = .loading
        result = nil
        do {
            preview = try await loadPreview()
            phase = .ready
        } catch {
            preview = nil
            phase = .failed(Self.message(for: error))
        }
    }

    /// Applies the exact plan shown in the sheet. Does nothing unless the sheet is in the
    /// confirmed `ready` state, so a double click cannot write or reboot twice.
    func apply() async {
        guard canApply else { return }
        phase = .applying
        do {
            result = try await applyPreparation()
            phase = .done
        } catch {
            phase = .failed(Self.message(for: error))
        }
    }

    static func message(for error: any Error) -> String {
        (error as? any LocalizedError)?.errorDescription ?? error.localizedDescription
    }
}
