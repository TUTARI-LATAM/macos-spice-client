import XCTest

/// UI smoke tests for the user-facing journeys. Ravada is hidden behind
/// `AppFeatureFlags.ravadaUI`, so these tests also pin its absence from every entry point.
/// Session tests need a SPICE server; the `.vv` journey only checks that a session window opens.
final class SpiceClientUITests: XCTestCase {
    override func setUp() {
        continueAfterFailure = false
    }

    @MainActor
    private func makeApp() -> XCUIApplication {
        let app = XCUIApplication()
        // Isolate the app from real saved Ravada profiles in case the feature flag is raised
        // again for development; with the flag off the store is never read at launch.
        app.launchEnvironment["SPICE_RAVADA_TEST_SUITE"] =
            "com.pawelwiecaszek.spiceclient.uitests.\(UUID().uuidString)"
        // The default-on clipboard notice is suppressed deterministically so the launch and
        // navigation tests never depend on its layout or on the user's persisted choice.
        app.launchEnvironment["SPICECLIENT_CLIPBOARD_WARNING"] = "never"
        return app
    }

    /// `#filePath` is `<repo>/App/Tests/SpiceClientUITests.swift` at build time.
    private func connectionFileFixture(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // App
            .deletingLastPathComponent() // repository root
            .appendingPathComponent("Packages/SpiceKit/Tests/Fixtures/vv/\(name)")
    }

    @MainActor
    func testLaunchOffersProxmoxAndOpenFileWithoutAnyRavadaEntryPoint() throws {
        let app = makeApp()
        app.launch()
        XCTAssertTrue(app.buttons["Open Connection File…"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Proxmox Virtual Machines…"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["openClientHelp"].firstMatch.exists)
        XCTAssertTrue(app.buttons["showMainSettings"].exists)
        XCTAssertFalse(app.buttons["My Ravada Desktops…"].exists)
        XCTAssertFalse(app.buttons["Open Ravada Portal…"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["openRavadaDesktops"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["ravadaFavoritePortals"].exists)
        XCTAssertFalse(app.buttons["returnToPortal"].exists)
        XCTAssertFalse(app.buttons["showPortalProfiles"].exists)
        XCTAssertFalse(app.buttons["showRavadaDesktops"].exists)
        XCTAssertEqual(app.windows.count, 1)

        app.menuBarItems["File"].click()
        XCTAssertTrue(app.menuItems["Open Connection File…"].exists)
        XCTAssertTrue(app.menuItems["Virtual Machines…"].exists)
        XCTAssertFalse(app.menuItems["My Ravada Desktops…"].exists)
        XCTAssertFalse(app.menuItems["Open Ravada Portal…"].exists)
        XCTAssertFalse(app.menuItems["Saved Ravada Portals"].exists)
        app.typeKey(.escape, modifierFlags: [])

        let screenshot = XCTAttachment(screenshot: app.windows["connectionsWindow"].screenshot())
        screenshot.name = "Connections with Proxmox and Open File only"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testProxmoxAndSettingsReuseOneWindowWithoutRavadaSettingsTab() throws {
        let app = makeApp()
        // Force the empty argument-domain value so the page does not read a real saved
        // Proxmox server (Keychain token) or start network work on this Mac.
        app.launchArguments = ["-proxmoxServers", "disabled-for-ui-tests"]
        app.launch()
        XCTAssertTrue(app.buttons["Proxmox Virtual Machines…"].waitForExistence(timeout: 10))
        app.buttons["Proxmox Virtual Machines…"].click()
        XCTAssertTrue(app.buttons["showConnectionsHome"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["Open Connection File…"].exists)
        XCTAssertFalse(app.buttons["returnToPortal"].exists)
        XCTAssertFalse(app.buttons["showPortalProfiles"].exists)
        XCTAssertEqual(app.windows.count, 1)

        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.descendants(matching: .any)["General"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["Proxmox"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["Downloads"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["Ravada"].firstMatch.exists)
        XCTAssertEqual(app.windows.count, 1)
        let screenshot = XCTAttachment(screenshot: app.windows["connectionsWindow"].screenshot())
        screenshot.name = "Settings without the Ravada tab"
        screenshot.lifetime = .keepAlways
        add(screenshot)

        app.buttons["showConnectionsHome"].click()
        XCTAssertTrue(app.buttons["Open Connection File…"].waitForExistence(timeout: 10))
        XCTAssertEqual(app.windows.count, 1)
    }

    @MainActor
    func testHelpOffersProxmoxAndConnectionFileHelpButNoRavadaTopic() throws {
        let app = makeApp()
        app.launch()
        XCTAssertTrue(app.buttons["Open Connection File…"].waitForExistence(timeout: 10))
        app.menuBarItems["Help"].click()
        app.menuItems["MacOS Spice Client Help"].click()
        let search = app.textFields["clientHelpSearch"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["clientHelpTopic-proxmox"].firstMatch.exists)
        XCTAssertTrue(app.descendants(matching: .any)["clientHelpTopic-keyboard"].firstMatch.exists)
        XCTAssertFalse(app.descendants(matching: .any)["clientHelpTopic-ravada"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Ravada & My Desktops"].exists)

        // Hidden Ravada sections must not be reachable through search either.
        search.click()
        search.typeText("Check Desktop Access")
        XCTAssertFalse(app.staticTexts["Diagnostics"].exists)

        search.typeKey("a", modifierFlags: .command)
        search.typeText("isochronous")
        app.descendants(matching: .any)["clientHelpTopic-devices"].firstMatch.click()
        XCTAssertTrue(app.staticTexts["Device limits"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.windows.count, 1)

        let screenshot = XCTAttachment(screenshot: app.windows["connectionsWindow"].screenshot())
        screenshot.name = "Offline Help without Ravada topics"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testOpeningAConnectionFileStartsASessionWindow() throws {
        let app = makeApp()
        let fixture = connectionFileFixture("crlf-bom.vv")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path), "missing fixture \(fixture.path)")
        app.open(fixture)
        // The fixture declares `title=second` and has a TLS port without a partial
        // secure-channels list, so it opens a session without the encryption prompt.
        let session = app.windows["second"]
        XCTAssertTrue(session.waitForExistence(timeout: 20))
        XCTAssertTrue(app.descendants(matching: .any)["showConnectionsFromVDI"].firstMatch.exists)
        let screenshot = XCTAttachment(screenshot: session.screenshot())
        screenshot.name = "Session opened from a .vv file"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }
}
