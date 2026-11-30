import XCTest

@MainActor
private func waitForSwitch(_ element: XCUIElement, on: Bool) -> Bool {
    let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", on ? "1" : "0"), object: element)
    return XCTWaiter.wait(for: [expectation], timeout: 5) == .completed
}

/// Runs in simulation mode: synthetic routes, no Apple or Google route requests.
@MainActor
final class SimulationUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUp() async throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += ["-simulationMode", "YES", "-disableLiveActivity", "YES",
                                "-diagnosticsTabEnabled", "YES", "-savedPlaces", "{}", "-recoveryEnabled", "NO"]
        app.launch()
    }

    /// SwiftUI lists drop rows that are off-screen, so scroll until the element exists.
    @discardableResult
    private func reveal(_ element: XCUIElement, up: Bool = true, attempts: Int = 5) -> Bool {
        for _ in 0..<attempts where !element.exists {
            up ? app.swipeUp() : app.swipeDown()
        }
        return element.waitForExistence(timeout: 3)
    }

    private func paste(_ text: String) {
        let field = app.textFields["pasteField"]
        if !field.waitForExistence(timeout: 3) {
            let disclosure = app.staticTexts["Coordinates or plus code"]
            XCTAssertTrue(reveal(disclosure))
            disclosure.tap()
        }
        XCTAssertTrue(reveal(field))
        field.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 5) { field.tap() }
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        field.typeText(text)
        app.buttons["usePastedButton"].tap()
    }

    func testNoKeyLaunchShowsSimulationBadge() {
        XCTAssertTrue(app.staticTexts["simulationBadge"].waitForExistence(timeout: 5)
                      || app.descendants(matching: .any)["simulationBadge"].exists)
    }

    func testRejectsShortPlusCode() {
        paste("7JCJ+8J")
        XCTAssertTrue(app.staticTexts["pasteError"].waitForExistence(timeout: 2))
    }

    func testCancelReturnsToPicker() {
        paste("12.9716, 77.5946")
        XCTAssertTrue(app.buttons["cancelDestinationButton"].waitForExistence(timeout: 3))
        app.buttons["cancelDestinationButton"].tap()
        XCTAssertTrue(reveal(app.textFields["searchField"], up: false))
    }

    func testConfirmStartAndStopSimulatedRide() {
        paste("12.9716, 77.5946")
        XCTAssertTrue(app.buttons["confirmDestinationButton"].waitForExistence(timeout: 3))
        app.buttons["confirmDestinationButton"].tap()
        let start = app.buttons["startNavigationButton"]
        XCTAssertTrue(start.waitForExistence(timeout: 3))
        start.tap()
        XCTAssertTrue(app.buttons["stopButton"].waitForExistence(timeout: 5))
        XCTAssertFalse(start.exists, "start is single-shot; repeated taps cannot restart the route")
        XCTAssertTrue(app.descendants(matching: .any)["currentTurn"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.descendants(matching: .any)["rideHealth"].waitForExistence(timeout: 5), "ride health is shown")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "navigating"
        shot.lifetime = .keepAlways
        add(shot)
        app.buttons["stopButton"].tap()
        XCTAssertTrue(reveal(app.textFields["searchField"], up: false))
    }

    func testSaveUseAndDeleteFavourite() {
        paste("12.9716, 77.5946")
        let toggle = app.switches["saveFavouriteToggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 10))
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(NSPredicate(format: "value == '1'").evaluate(with: toggle)
                      || XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == '1'"),
                                                                       object: toggle)], timeout: 5) == .completed)
        let label = app.textFields["labelField"]
        label.tap()
        if !app.keyboards.firstMatch.waitForExistence(timeout: 5) { label.tap() }
        let name = "Office\(Int.random(in: 1000...9999))"
        label.typeText(name)
        XCTAssertEqual(label.value as? String, name)
        app.buttons["confirmDestinationButton"].tap()
        let cancelPreview = app.buttons["cancelPreviewButton"]
        XCTAssertTrue(cancelPreview.waitForExistence(timeout: 5))
        cancelPreview.tap()

        let favourite = app.buttons["favourite-\(name)"]
        XCTAssertTrue(reveal(favourite))
        favourite.tap()
        XCTAssertTrue(app.buttons["cancelDestinationButton"].waitForExistence(timeout: 3))
        app.buttons["cancelDestinationButton"].tap()

        favourite.swipeLeft()
        app.buttons["Delete"].tap()
        XCTAssertFalse(favourite.waitForExistence(timeout: 2))
    }

    /// Regression: one test frame used to start a hidden session that locked the panel.
    func testDiagnosticTestFramesDoNotLockThePanel() {
        app.buttons["Diagnostics"].tap()
        let left = app.buttons["test-Left 250 m"]
        let right = app.buttons["test-Right 250 m"]
        XCTAssertTrue(reveal(left))
        left.tap()
        XCTAssertTrue(right.isEnabled)
        right.tap()
        let clear = app.buttons["clearDashboardButton"]
        XCTAssertTrue(reveal(clear))
        XCTAssertTrue(clear.isEnabled)
        clear.tap()
        sleep(6)
        for _ in 0..<3 where !left.exists { app.swipeDown() }
        XCTAssertTrue(left.isEnabled, "panel stays usable after the frame expires")
        left.tap()
        let rows = app.descendants(matching: .any).matching(identifier: "recentFrame")
        for _ in 0..<4 where rows.count < 3 { app.swipeUp() }
        XCTAssertEqual(rows.count, 3)
    }

    func testMapTabOffersLongPressAndRecentre() {
        app.buttons["Map"].tap()
        XCTAssertTrue(app.staticTexts["Long-press to set a destination"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["Re-centre map"].exists)
    }

    func testCustomStatusControlsEnableWithToggle() {
        app.buttons["Diagnostics"].tap()
        let toggle = app.switches["customStatusToggle"]
        for _ in 0..<4 where !toggle.exists { app.swipeUp() }
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        let raw = app.textFields["customRawBytes"]
        for _ in 0..<3 where !raw.exists { app.swipeUp() }
        XCTAssertTrue(raw.waitForExistence(timeout: 5))
        XCTAssertFalse(raw.isEnabled)
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(waitForSwitch(toggle, on: true))
        for _ in 0..<3 where !raw.exists { app.swipeUp() }
        XCTAssertTrue(raw.waitForExistence(timeout: 5))
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: raw)
        XCTAssertEqual(XCTWaiter.wait(for: [enabled], timeout: 5), .completed)
    }

    func testRideSettingsAndShortcutsAreReachable() {
        XCTAssertTrue(app.buttons["shortcut-Home"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["shortcut-Home"].isEnabled, "the launch fixture has no saved Home")
        app.buttons["rideSettingsButton"].tap()
        let voice = app.switches["voiceToggle"]
        XCTAssertTrue(voice.waitForExistence(timeout: 5))
        XCTAssertTrue(app.switches["avoidTollsToggle"].exists)
        XCTAssertFalse(app.buttons["testAudioButton"].exists)
        let simulation = app.switches["settingsSimulationToggle"]
        for _ in 0..<4 where !simulation.isHittable { app.swipeUp() }
        XCTAssertTrue(simulation.isHittable, "Simulation remains accessible without the Diagnostics tab")
        app.buttons["Done"].tap()
    }

    func testConsolePresetSendsOnTap() {
        app.buttons["Diagnostics"].tap()
        let link = app.buttons["bluetoothConsoleLink"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let preset = app.buttons["Missed call from TEST"]
        for _ in 0..<4 where !preset.exists { app.swipeUp() }
        XCTAssertTrue(preset.waitForExistence(timeout: 5))
        preset.tap()
        for _ in 0..<4 where !app.textViews["consoleHex"].exists && !app.textFields["consoleHex"].exists { app.swipeDown() }
        let hex = app.textViews["consoleHex"].exists ? app.textViews["consoleHex"] : app.textFields["consoleHex"]
        XCTAssertTrue((hex.value as? String ?? "").hasPrefix("01 04 54 45 53 54"))
        let attempt = app.staticTexts["Bike not connected."]
        for _ in 0..<6 where !attempt.exists { app.swipeUp() }
        XCTAssertTrue(attempt.waitForExistence(timeout: 5), "tapping sent it; the simulator has no bike")
    }

    func testManualChecklistSendsAndRecordsResults() {
        app.buttons["Diagnostics"].tap()
        let link = app.buttons["manualChecklistLink"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        let send = app.buttons["Turn right, 300 m"].firstMatch
        XCTAssertTrue(send.waitForExistence(timeout: 10))
        send.tap()
        XCTAssertTrue(app.staticTexts["Last: Bike not connected."].waitForExistence(timeout: 5),
                      "tapping sent it; the simulator has no bike")
        let outcome = app.segmentedControls["outcome.nav.turn"]
        XCTAssertTrue(outcome.waitForExistence(timeout: 5))
        outcome.buttons["Nothing"].tap()
        XCTAssertTrue(outcome.buttons["Nothing"].isSelected)
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label BEGINSWITH '1 of '")).firstMatch.exists)
    }

    func testBikeCheckWaitsForTheBikeAndTheRider() {
        app.buttons["Bike"].tap()
        let link = app.buttons["bikeSetupLink"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(app.staticTexts["Step 1 of 9: Park safely"].waitForExistence(timeout: 5))
        app.buttons["setupNext"].tap()
        XCTAssertTrue(app.staticTexts["Step 2 of 9: Connect"].waitForExistence(timeout: 5))
        app.buttons["setupNext"].tap()
        XCTAssertTrue(app.staticTexts["Connect to the bike on the Bike tab first."].waitForExistence(timeout: 5),
                      "no step is skipped without a connected bike")
    }

    func testSettingsOfferVoiceHistoryAndRecoveryChoices() {
        let settings = app.buttons["rideSettingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.segmentedControls["voiceStylePicker"].waitForExistence(timeout: 5))
        let recovery = app.switches["recoveryToggle"]
        for _ in 0..<4 where !recovery.isHittable { app.swipeUp() }
        recovery.switches.firstMatch.tap()
        XCTAssertTrue(app.alerts["Keep interrupted rides?"].waitForExistence(timeout: 5), "turning it on explains first")
        app.alerts.buttons["Cancel"].tap()
        let history = app.switches["historyToggle"]
        for _ in 0..<3 where !history.exists { app.swipeUp() }
        XCTAssertTrue(history.waitForExistence(timeout: 5))
    }

    /// The test runner is a separate process from the same developer team, like the
    /// Share extension, so this exercises the real cross-app hand-off.
    func testSharedLinkFromAnotherProcessOpensConfirmation() {
        app.terminate()
        UIPasteboard(name: UIPasteboard.Name("com.n250ride.share-inbox"), create: true)?
            .setValue("Lalbagh https://maps.apple.com/?ll=12.9498,77.5866&q=Lalbagh", forPasteboardType: "public.utf8-plain-text")
        app.launch()
        XCTAssertTrue(app.buttons["cancelDestinationButton"].waitForExistence(timeout: 15))
        XCTAssertEqual(app.textFields["labelField"].value as? String, "Lalbagh")
        app.buttons["cancelDestinationButton"].tap()
    }
}

@MainActor
final class RideTabUITests: XCTestCase {
    func testDiagnosticsIsHiddenUntilEnabledInSettings() {
        continueAfterFailure = false
        let app = XCUIApplication()
        let arguments = ["-simulationMode", "YES", "-disableLiveActivity", "YES"]
        app.launchArguments += arguments + ["-diagnosticsTabEnabled", "NO"]
        app.launch()

        XCTAssertTrue(app.buttons["History"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Diagnostics"].exists, "this launch starts with Diagnostics disabled")
        setDiagnostics(true, in: app)
        XCTAssertTrue(app.buttons["Diagnostics"].waitForExistence(timeout: 5))

        app.terminate()
        app.launchArguments = arguments // read back the choices saved by the test, not the launch override
        app.launch()
        let diagnostics = app.buttons["Diagnostics"]
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 5), "Opt-in should persist after relaunch")
        diagnostics.tap()
        XCTAssertTrue(app.buttons["bluetoothConsoleLink"].waitForExistence(timeout: 5))

        app.buttons["Ride"].tap()
        setDiagnostics(false, in: app)
        XCTAssertFalse(diagnostics.waitForExistence(timeout: 2))
        XCTAssertTrue(app.buttons["History"].exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["History"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["Diagnostics"].exists, "Opting out should persist after relaunch")
    }

    func testHistoryOpensRecapsAndKeepsRecordingConsent() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments += ["-simulationMode", "YES", "-disableLiveActivity", "YES",
                                "-rideTracksEnabled", "NO"]
        app.launch()

        app.buttons["History"].tap()
        XCTAssertTrue(app.staticTexts["Ride summaries"].waitForExistence(timeout: 5))
        let recaps = app.buttons["historyRecapsLink"]
        XCTAssertTrue(recaps.waitForExistence(timeout: 5))
        recaps.tap()

        let recording = app.switches["trackRecordingToggle"]
        XCTAssertTrue(recording.waitForExistence(timeout: 5))
        XCTAssertEqual(recording.value as? String, "0")
        recording.switches.firstMatch.tap()
        let disclosure = app.alerts["Record GPS tracks?"]
        XCTAssertTrue(disclosure.waitForExistence(timeout: 5))
        disclosure.buttons["Cancel"].tap()
        XCTAssertEqual(recording.value as? String, "0", "Cancelling must not enable GPS recording")
    }

    private func setDiagnostics(_ enabled: Bool, in app: XCUIApplication) {
        let settings = app.buttons["rideSettingsButton"]
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        let toggle = app.switches["diagnosticsTabToggle"]
        for _ in 0..<6 where !toggle.isHittable { app.swipeUp() }
        XCTAssertTrue(toggle.isHittable)
        XCTAssertEqual(toggle.value as? String, enabled ? "0" : "1")
        toggle.switches.firstMatch.tap()
        XCTAssertTrue(waitForSwitch(toggle, on: enabled))
        app.buttons["Done"].tap()
    }
}
