import AppKit
import Carbon.HIToolbox

/// Decides whether a modifier event is the local "release the captured pointer and keys"
/// escape hatch.
///
/// Right Command is a natural panic key on a Mac keyboard: it is adjacent to the pointer
/// keys and is not part of normal typing. It is only intercepted while this session has
/// actually captured the pointer, so it keeps its normal Command/Super forwarding otherwise.
enum CaptureEscapePolicy {
    static func releasesCapture(keyCode: UInt16,
                                modifierFlags: NSEvent.ModifierFlags,
                                isCaptured: Bool) -> Bool {
        isCaptured
            && keyCode == UInt16(kVK_RightCommand)
            && modifierFlags.contains(.command)
    }
}
