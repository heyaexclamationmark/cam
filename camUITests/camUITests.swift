import XCTest

final class camUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testCameraControlsAreVisibleAtLaunch() {
        let app = XCUIApplication()
        app.launch()

        XCTAssertTrue(app.buttons["camera.shutter"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["camera.captureMode.slow"].exists)
        XCTAssertTrue(app.buttons["camera.whiteBalance"].exists)
    }

    @MainActor
    func testSwitchingModesAndZoomPresetsUpdatesTheReadout() throws {
        let app = try launchDeviceCamera()

        let fastMode = app.buttons["camera.captureMode.fast"]
        fastMode.tap()
        XCTAssertTrue(fastMode.wait(for: \.isSelected, toEqual: true, timeout: 5))

        app.buttons["camera.lens.35"].tap()
        XCTAssertTrue(app.staticTexts["35mm"].waitForExistence(timeout: 5))

        app.buttons["camera.whiteBalance"].tap()
        let daylight = app.buttons["camera.whiteBalance.daylight"]
        XCTAssertTrue(daylight.waitForExistence(timeout: 5))
        daylight.tap()
        XCTAssertTrue(app.buttons["camera.whiteBalance"].wait(for: \.label, toEqual: "Daylight", timeout: 5))
    }

    @MainActor
    func testSelectingTelephotoTwiceKeepsShutterAvailable() throws {
        let app = try launchDeviceCamera()
        let telephoto = app.buttons["camera.lens.100"]
        let shutter = app.buttons["camera.shutter"]

        telephoto.tap()
        let unavailable = app.alerts["Camera"].staticTexts["4x is not available."]
        if unavailable.exists {
            throw XCTSkip("This iPhone does not have a telephoto camera.")
        }
        XCTAssertTrue(app.staticTexts["100mm"].waitForExistence(timeout: 5))
        XCTAssertTrue(shutter.wait(for: \.isEnabled, toEqual: true, timeout: 5))

        telephoto.tap()
        XCTAssertTrue(shutter.wait(for: \.isEnabled, toEqual: true, timeout: 5))

        app.buttons["camera.lens.24"].tap()
        XCTAssertTrue(app.staticTexts["24mm"].waitForExistence(timeout: 5))
    }

    /// Opt in on a physical iPhone with TEST_RUNNER_CAMERA_CAPTURE_SMOKE_TEST=1.
    /// This uses the normal camera flow and writes the test captures to Photos.
    @MainActor
    func testCaptureProducesReviewInBothModes() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CAMERA_CAPTURE_SMOKE_TEST"] == "1")

        let app = try launchDeviceCamera()
        app.buttons["camera.lens.35"].tap()
        XCTAssertTrue(app.staticTexts["35mm"].waitForExistence(timeout: 5))

        let shutter = app.buttons["camera.shutter"]
        let review = app.images["camera.review"]
        for mode in ["slow", "fast"] {
            let pickerButton = app.buttons["camera.captureMode.\(mode)"]
            if !pickerButton.isSelected {
                pickerButton.tap()
            }
            XCTAssertTrue(pickerButton.wait(for: \.isSelected, toEqual: true, timeout: 5))

            shutter.tap()
            let didReview = try await waitForReview(review, in: app)
            XCTAssertTrue(didReview, "Expected JPEG review in \(mode) mode. \(app.alerts["Camera"].debugDescription)")
            XCTAssertTrue(review.waitForNonExistence(timeout: 5))
            XCTAssertFalse(app.alerts["Camera"].exists, "The \(mode) capture reported an error.")
        }
    }

    @MainActor
    private func waitForReview(_ review: XCUIElement, in app: XCUIApplication) async throws -> Bool {
        // XCTest's standard wait can miss the review because it is visible for one second.
        let deadline = ContinuousClock.now + .seconds(12)
        while ContinuousClock.now < deadline {
            if review.exists { return true }
            if app.alerts["Camera"].exists { return false }
            try await Task.sleep(for: .milliseconds(75))
        }
        return false
    }

    @MainActor
    func testLaunchPerformance() {
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }

    @MainActor
    private func launchDeviceCamera() throws -> XCUIApplication {
        #if targetEnvironment(simulator)
        throw XCTSkip("This test needs a physical iPhone camera.")
        #else
        let app = XCUIApplication()
        app.launch()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let permission = springboard.alerts.firstMatch
        if permission.exists {
            let allow = permission.buttons["Allow"]
            let ok = permission.buttons["OK"]
            if allow.exists {
                allow.tap()
            } else if ok.exists {
                ok.tap()
            }
        }

        XCTAssertTrue(app.buttons["camera.shutter"].wait(for: \.isEnabled, toEqual: true, timeout: 10))
        return app
        #endif
    }
}
