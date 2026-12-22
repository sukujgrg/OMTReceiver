import XCTest

final class ReceiverInterfaceTests: XCTestCase {
    @MainActor
    func testLaunchPresentsNativeSourcePicker() {
        let app = XCUIApplication()
        app.launchEnvironment["OMT_UNIT_TESTS"] = "1"
        XCUIRemote.shared.press(.home)
        app.launch()
        XCTAssertTrue(app.buttons["manual-address"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["OMT Receiver"].exists)
        XCTAssertFalse(app.buttons["disconnect"].exists)
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "OMT source picker"
        shot.lifetime = .keepAlways
        add(shot)
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5)
                      || app.state != .runningForeground,
                      "Back at the source picker must leave the app.")
    }

    @MainActor
    func testPrivacyAndLicencesAreReadableWithRemoteAndReturnToControls() {
        let app = XCUIApplication()
        app.launchEnvironment["OMT_UNIT_TESTS"] = "1"
        app.launch()
        let about = app.buttons["about"]
        XCTAssertTrue(about.waitForExistence(timeout: 10))
        let remote = XCUIRemote.shared
        for _ in 0..<8 {
            if about.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(about.hasFocus, "Remote navigation must reach About.")
        guard about.hasFocus else { return }
        remote.press(.select)
        let privacy = app.cells.containing(.button, identifier: "information-privacy").firstMatch
        XCTAssertTrue(privacy.waitForExistence(timeout: 5))
        for _ in 0..<8 {
            if privacy.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(privacy.hasFocus)
        guard privacy.hasFocus else { return }
        remote.press(.select)
        let document = app.descendants(matching: .any).matching(identifier: "information-privacy-document").firstMatch
        XCTAssertTrue(document.waitForExistence(timeout: 5))
        let paragraph = app.staticTexts["information-privacy-paragraph-7"]
        XCTAssertFalse(paragraph.isHittable, "The policy footer starts below the visible page.")
        for _ in 0..<12 {
            if paragraph.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(paragraph.hasFocus, "Remote navigation must scroll to the policy footer.")
        XCTAssertTrue(paragraph.isHittable)
        remote.press(.menu)
        let licences = app.cells.containing(.button, identifier: "information-licences").firstMatch
        XCTAssertTrue(licences.waitForExistence(timeout: 5), "Back should pop to the information list.")
        for _ in 0..<6 {
            if licences.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(licences.hasFocus)
        guard licences.hasFocus else { return }
        remote.press(.select)
        let notice = app.descendants(matching: .any).matching(identifier: "information-licences-document").firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "MIT License")).firstMatch.exists)
        remote.press(.menu)
        XCTAssertTrue(app.buttons["Done"].waitForExistence(timeout: 5))
        remote.press(.menu)
        XCTAssertTrue(about.waitForExistence(timeout: 5))
        XCTAssertTrue(about.hasFocus, "Dismissing information should restore focus to About.")
        XCTAssertTrue(app.buttons["manual-address"].exists)
        XCTAssertFalse(app.buttons["disconnect"].exists)
    }

    @MainActor
    func testCleanFeedIgnoresSwipeAndPlayPauseAndBackOpensMainPanelThenExits() {
        let app = XCUIApplication()
        app.launchEnvironment["OMT_UNIT_TESTS"] = "1"
        app.launchArguments += ["-manualSourceAddress", "127.0.0.1:6400"]
        XCUIRemote.shared.press(.home)
        app.launch()
        let manual = app.buttons["manual-address"]
        XCTAssertTrue(manual.waitForExistence(timeout: 10))
        let remote = XCUIRemote.shared
        for _ in 0..<8 {
            if manual.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(manual.hasFocus)
        guard manual.hasFocus else { return }
        remote.press(.select)

        let connectButton = app.buttons["connect-manual"]
        XCTAssertTrue(connectButton.waitForExistence(timeout: 5))
        for _ in 0..<6 {
            if connectButton.hasFocus { break }
            remote.press(.down)
        }
        if !connectButton.hasFocus {
            for _ in 0..<4 {
                if connectButton.hasFocus { break }
                remote.press(.left)
            }
        }
        if !connectButton.hasFocus {
            for _ in 0..<4 {
                if connectButton.hasFocus { break }
                remote.press(.right)
            }
        }
        XCTAssertTrue(connectButton.hasFocus)
        guard connectButton.hasFocus else { return }
        remote.press(.select)

        let fullscreen = app.descendants(matching: .any).matching(identifier: "fullscreen-video").firstMatch
        XCTAssertTrue(fullscreen.waitForExistence(timeout: 5), "Connecting must dismiss the main panel to clean feed.")
        XCTAssertFalse(app.buttons["disconnect"].exists)

        // Swipes and Play/Pause must be ignored on the clean feed.
        remote.press(.up)
        remote.press(.down)
        remote.press(.left)
        remote.press(.right)
        remote.press(.playPause)
        XCTAssertTrue(fullscreen.exists)
        XCTAssertFalse(app.buttons["disconnect"].exists)

        // First Back opens the main panel.
        remote.press(.menu)
        XCTAssertTrue(app.buttons["disconnect"].waitForExistence(timeout: 5), "First Back must open the main panel.")

        // Back from the main panel leaves the app.
        remote.press(.menu)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5)
                      || app.state != .runningForeground,
                      "Back from the main panel must leave the app.")
    }

    @MainActor
    func testCutToBlackEntersCleanFeedAndBackOpensMainPanelToDisconnect() {
        let app = XCUIApplication()
        app.launchEnvironment["OMT_UNIT_TESTS"] = "1"
        XCUIRemote.shared.press(.home)
        app.launch()
        let blackButton = app.buttons["cut-black"]
        XCTAssertTrue(blackButton.waitForExistence(timeout: 10), "Black button must be visible on the source picker.")
        let remote = XCUIRemote.shared
        // Move to the Playback column on the right, then down to Black.
        remote.press(.right)
        for _ in 0..<10 {
            if blackButton.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(blackButton.hasFocus, "Remote navigation must reach Black.")
        guard blackButton.hasFocus else { return }
        remote.press(.select)

        let fullscreen = app.descendants(matching: .any).matching(identifier: "fullscreen-video").firstMatch
        XCTAssertTrue(fullscreen.waitForExistence(timeout: 5), "Cut to Black must enter clean feed.")
        XCTAssertFalse(app.buttons["disconnect"].exists)

        // Back from Black clean feed opens the main panel.
        remote.press(.menu)
        let disconnect = app.buttons["disconnect"]
        XCTAssertTrue(disconnect.waitForExistence(timeout: 5), "Back from Black clean feed must open the main panel.")
        XCTAssertFalse(blackButton.exists, "Black button is hidden while already in Black.")

        // Navigate to Disconnect and return to the source picker.
        for _ in 0..<10 {
            if disconnect.hasFocus { break }
            remote.press(.down)
        }
        if !disconnect.hasFocus {
            for _ in 0..<8 { remote.press(.up) }
            remote.press(.right)
            for _ in 0..<10 {
                if disconnect.hasFocus { break }
                remote.press(.down)
            }
        }
        XCTAssertTrue(disconnect.hasFocus, "Remote navigation must reach Disconnect.")
        guard disconnect.hasFocus else { return }
        remote.press(.select)
        XCTAssertTrue(app.buttons["manual-address"].waitForExistence(timeout: 5))
        XCTAssertFalse(disconnect.exists)
        XCTAssertTrue(blackButton.waitForExistence(timeout: 5))
    }

    /// Opt-in test with the SDK fixture's genuine interlaced pattern. The normal
    /// scheme has no external sender dependency and skips this check.
    @MainActor
    func testInterlacedPlaybackFieldOrderIsOperableWithTheRemote() throws {
        guard ProcessInfo.processInfo.environment["OMT_RUN_INTEROP"] == "1",
              ProcessInfo.processInfo.environment["OMT_RUN_INTERLACED_INTEROP"] == "1" else {
            throw XCTSkip("Run the interop scheme with OMT_RUN_INTERLACED_INTEROP=1 and an interlaced SDK fixture.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["OMT_UNIT_TESTS"] = "0"
        app.launch()
        let source = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "OMTReceiver Test Pattern")).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 25))
        let remote = XCUIRemote.shared
        for _ in 0..<10 {
            if source.hasFocus { break }
            remote.press(.up)
        }
        XCTAssertTrue(source.hasFocus)
        guard source.hasFocus else { return }
        remote.press(.select)
        let fullscreen = app.descendants(matching: .any).matching(identifier: "fullscreen-video").firstMatch
        XCTAssertTrue(fullscreen.waitForExistence(timeout: 20))
        remote.press(.menu)
        let order = app.descendants(matching: .any).matching(identifier: "interlaced-field-order").firstMatch
        XCTAssertTrue(order.waitForExistence(timeout: 5))
        let top = app.buttons["Top first"]
        let bottom = app.buttons["Bottom first"]
        remote.press(.right)
        for _ in 0..<8 {
            if top.hasFocus { break }
            remote.press(.down)
        }
        XCTAssertTrue(top.hasFocus, "Remote must reach the field-order choices.")
        guard top.hasFocus else { return }
        remote.press(.right)
        XCTAssertTrue(bottom.isSelected, "The reconnected source must retain the selected field order.")
        let disconnect = app.buttons["disconnect"]
        XCTAssertTrue(disconnect.isHittable)
        for _ in 0..<10 {
            if disconnect.hasFocus { break }
            remote.press(.down)
        }
        if !disconnect.hasFocus { remote.press(.right) }
        XCTAssertTrue(disconnect.hasFocus, "Disconnect must remain reachable with the remote.")
        guard disconnect.hasFocus else { return }
        remote.press(.select)
        XCTAssertTrue(app.buttons["manual-address"].waitForExistence(timeout: 5))
        XCTAssertFalse(disconnect.exists)
        XCTAssertFalse(order.exists)
    }

    /// Run with an independent official-SDK sender already publishing the test
    /// source. This is an opt-in runtime interoperability and remote-focus check.
    @MainActor
    func testOfficialSourcePlaysFullscreenAndRemoteReturnsToControls() throws {
        guard ProcessInfo.processInfo.environment["OMT_RUN_INTEROP"] == "1" else {
            throw XCTSkip("Use the OMTReceiverInterop scheme with the official SDK fixture publishing OMTReceiver Test Pattern.")
        }
        let app = XCUIApplication()
        app.launchEnvironment["OMT_UNIT_TESTS"] = "0"
        app.launch()
        let predicate = NSPredicate(format: "label CONTAINS %@", "OMTReceiver Test Pattern")
        let source = app.buttons.matching(predicate).firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 25), "The official sender must be discovered through Bonjour.")
        let remote = XCUIRemote.shared
        for _ in 0..<8 {
            if source.hasFocus { break }
            remote.press(.up)
        }
        XCTAssertTrue(source.hasFocus, "Remote navigation must reach the source row.")
        guard source.hasFocus else { return }
        remote.press(.select)
        let fullscreen = app.descendants(matching: .any).matching(identifier: "fullscreen-video").firstMatch
        XCTAssertTrue(fullscreen.waitForExistence(timeout: 20), "Clean feed must appear after selecting a source.")
        guard fullscreen.exists else { return }
        XCTAssertFalse(app.buttons["disconnect"].exists)
        // Swipes and Play/Pause do nothing on clean feed.
        remote.press(.down)
        remote.press(.playPause)
        XCTAssertTrue(fullscreen.exists)
        XCTAssertFalse(app.buttons["disconnect"].exists)
        // First Back opens the main panel.
        remote.press(.menu)
        XCTAssertTrue(app.buttons["disconnect"].waitForExistence(timeout: 5), "First Back must open the main panel.")
        // Back from the main panel leaves the app.
        remote.press(.menu)
        XCTAssertTrue(app.wait(for: .runningBackground, timeout: 5)
                      || app.state != .runningForeground,
                      "Back from the main panel must leave the app.")
    }
}
