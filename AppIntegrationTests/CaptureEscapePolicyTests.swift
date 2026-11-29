import AppKit
import Carbon.HIToolbox
import Testing
@testable import SpiceClient

@MainActor
struct CaptureEscapePolicyTests {
    @Test func rightCommandReleasesOnlyWhenCaptured() {
        let flags: NSEvent.ModifierFlags = [.command]
        #expect(CaptureEscapePolicy.releasesCapture(keyCode: UInt16(kVK_RightCommand),
                                                    modifierFlags: flags, isCaptured: true))
        #expect(!CaptureEscapePolicy.releasesCapture(keyCode: UInt16(kVK_RightCommand),
                                                     modifierFlags: flags, isCaptured: false))
    }

    @Test func otherKeysAndModifiersDoNotRelease() {
        #expect(!CaptureEscapePolicy.releasesCapture(keyCode: UInt16(kVK_Command),
                                                     modifierFlags: [.command], isCaptured: true))
        #expect(!CaptureEscapePolicy.releasesCapture(keyCode: UInt16(kVK_RightCommand),
                                                     modifierFlags: [], isCaptured: true))
        #expect(!CaptureEscapePolicy.releasesCapture(keyCode: UInt16(kVK_ANSI_R),
                                                     modifierFlags: [.control, .option], isCaptured: true))
    }
}
