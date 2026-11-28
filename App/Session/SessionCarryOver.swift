import Foundation

/// What the user had shared with the guest when the connection dropped.
struct SessionCarryOver: Equatable {
    var usbDevices: [UInt64] = []
    var isos: [URL] = []
    var smartcardReader: String?
    var microphone = false
    /// Session-scoped clipboard sharing choice, if the user made one (nil = follow General).
    var clipboardSharing: Bool?

    var isEmpty: Bool {
        usbDevices.isEmpty && isos.isEmpty && smartcardReader == nil && !microphone
            && clipboardSharing == nil
    }
}
