import Foundation
import Testing
@testable import SpiceClient

/// Regression coverage for the hidden Ravada UI (`AppFeatureFlags.ravadaUI`).
///
/// The Ravada implementation stays compiled and tested; these tests only pin the user-facing
/// surface. Re-enabling the feature means flipping the flag and updating the expectations here
/// and in `App/Tests/SpiceClientUITests.swift`, where the pre-flag journey is asserted.
@MainActor
struct RavadaUIHiddenTests {
    @Test func ravadaUIIsDisabled() {
        #expect(AppFeatureFlags.ravadaUI == false)
    }

    @Test func helpKeepsProxmoxAndConnectionFileTopicsAndHidesRavada() {
        let visible = ClientHelpContent.visibleTopics
        #expect(visible.contains { $0.id == "proxmox" })
        #expect(visible.contains { $0.id == "start" })
        #expect(visible.contains { $0.id == "keyboard" })
        #expect(visible.contains { $0.id == "ravada" } == AppFeatureFlags.ravadaUI)
        if !AppFeatureFlags.ravadaUI {
            // No visible Help text should advertise a Ravada-only screen or action.
            for topic in visible {
                #expect(!topic.title.localizedStandardContains("Ravada"))
                #expect(!topic.summary.localizedStandardContains("Ravada"))
                for section in topic.visibleSections {
                    #expect(!section.title.localizedStandardContains("Ravada"))
                    #expect(!section.text.localizedStandardContains("Ravada"))
                }
            }
            // A hidden section's text must not answer a search either.
            let troubleshooting = visible.first { $0.id == "troubleshooting" }
            #expect(troubleshooting?.matches("Check Desktop Access") == false)
        }
        // The full catalog still keeps the Ravada topic and its sections for later.
        let ravada = ClientHelpContent.topics.first { $0.id == "ravada" }
        #expect(ravada?.requiresRavadaUI == true)
        #expect(ravada?.sections.isEmpty == false)
        let troubleshooting = ClientHelpContent.topics.first { $0.id == "troubleshooting" }
        #expect(troubleshooting?.sections.contains { $0.title == "Diagnostics" && $0.requiresRavadaUI } == true)
    }

    @Test func ravadaPagesAreNotReachableFromTheMainWindow() throws {
        let suite = "ravada-hidden-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let navigation = MainWindowController(portals: RavadaPortalStore(defaults: defaults))
        defer { navigation.close() }
        navigation.showHome()
        #expect(navigation.page == .home)
        if AppFeatureFlags.ravadaUI { return }
        navigation.showPortals()
        #expect(navigation.page == .home)
        navigation.showPortal()
        #expect(navigation.page == .home)
        navigation.showPortal(profileID: UUID())
        #expect(navigation.page == .home)
        navigation.showDesktops()
        #expect(navigation.page == .home)
        // No portal WebKit model or desktop store was created by the refused navigation.
        #expect(navigation.model == nil)
        #expect(navigation.desktopStore == nil)
    }
}
