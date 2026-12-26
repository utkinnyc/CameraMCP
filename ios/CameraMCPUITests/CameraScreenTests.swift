import XCTest

/// Run on a paired iPhone in portrait or landscape with camera, microphone and add-only Photos access.
/// The capture tests intentionally save two photos and one short clip.
@MainActor
final class CameraScreenTests: XCTestCase {
    private let app = XCUIApplication()
    private func tap(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
        let system = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        if system.otherElements["NotificationShortLookView"].firstMatch.exists {
            _ = system.otherElements["NotificationShortLookView"].firstMatch.waitForNonExistence(timeout: 8)
        }
        XCTAssertFalse(system.alerts.firstMatch.exists, "A system alert needs attention")
        let button = app.buttons[label].firstMatch
        XCTAssertTrue(button.exists || button.waitForExistence(timeout: 4), "Missing \(label)", file: file, line: line)
        XCTAssertTrue(button.isEnabled, "Disabled \(label)", file: file, line: line)
        button.tap()
    }
    private func reveal(_ element: XCUIElement) {
        guard app.frame.width > app.frame.height else { return }
        let list = app.collectionViews.firstMatch
        guard list.exists else { return }
        // Move less than a page and stop before lifting. A flick can skip a
        // whole section and leave the target hidden under the navigation bar.
        let upper = list.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.38))
        let lower = list.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.75))
        for _ in 0..<3 {
            if element.exists && element.isHittable { return }
            let above = element.exists && element.frame.midY < list.frame.midY
            let start = above ? upper : lower
            start.press(forDuration: 0.08, thenDragTo: above ? lower : upper,
                        withVelocity: .slow, thenHoldForDuration: 0.25)
        }
    }

    private func choose(_ control: String, _ value: String) {
        let picker = app.descendants(matching: .any)[control].firstMatch
        reveal(picker)
        XCTAssertTrue(picker.wait(for: \.isHittable, toEqual: true, timeout: 6))
        picker.tap()
        // In landscape the format menu opens centered on the current rate.
        // Scroll within the menu, not the form behind it.
        if control == "video.format", !(app.buttons[value].exists && app.buttons[value].isHittable) {
            let current = value == "4K 30 fps" ? "HD 30 fps" : "4K 30 fps"
            let selection = app.buttons[current]
            if value.hasPrefix("4K") { selection.swipeDown(velocity: .slow) }
            else { selection.swipeUp(velocity: .slow) }
        }
        tap(value)
        XCTAssertTrue(picker.wait(for: \.isHittable, toEqual: true, timeout: 8))
        let displayed = [picker.label, picker.value as? String ?? ""].joined(separator: " ")
        XCTAssertTrue(displayed.contains(value), "Expected \(value) in \(displayed)")
    }

    private func inspect(_ name: String) {
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = name
        image.lifetime = .deleteOnSuccess
        add(image)
    }
    override func setUp() async throws {
        continueAfterFailure = false
        app.launch()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["1× lens"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["Starting camera…"].waitForNonExistence(timeout: 6))
        print("Camera layout", app.frame)
    }

    func testCaptureLayout() {
        inspect("Layout")
        let frame = app.frame
        let shutter = app.buttons["Video mode"].isSelected ? app.buttons["Record"] : app.buttons["Take photo"]
        let exposure = app.buttons["Exposure"]
        let focus = app.buttons["Focus"]
        if frame.width > frame.height {
            XCTAssertLessThan(exposure.frame.maxX, shutter.frame.minX)
            XCTAssertLessThanOrEqual(exposure.frame.maxY, focus.frame.minY)
        } else {
            XCTAssertLessThan(exposure.frame.maxY, shutter.frame.minY)
            XCTAssertLessThanOrEqual(exposure.frame.maxX, focus.frame.minX)
        }
        for button in [exposure, focus, shutter, app.buttons["Monitor tools"], app.buttons["Last capture"], app.buttons["Flip camera"]] {
            XCTAssertTrue(button.isHittable, button.label)
            XCTAssertTrue(frame.contains(button.frame), button.label)
        }
    }

    func testDisconnectedCamera() {
        XCTAssertFalse(app.buttons["camera.gimbal"].exists)
        XCTAssertFalse(app.buttons["Center"].exists)
        inspect("Camera")
        tap("Connect")
        inspect("Connect")
        XCTAssertFalse(app.staticTexts["Gimbal off"].exists)
        XCTAssertFalse(app.staticTexts["Gimbal…"].exists)
        XCTAssertFalse(app.staticTexts["Bluetooth"].exists)
        XCTAssertFalse(app.buttons["Developer"].exists)
        XCTAssertFalse(app.buttons["Connect gimbal"].exists)
        XCTAssertFalse(app.staticTexts["This hub's addresses"].exists)
        XCTAssertTrue(app.buttons["Pair browser"].exists)
        tap("Add-ons")
        inspect("Addons")
        let gimbal = app.switches.firstMatch
        if gimbal.exists && gimbal.value as? String == "1" {
            XCTAssertTrue(app.buttons["Connect gimbal"].isEnabled)
            XCTAssertFalse(app.buttons["Stop looking"].exists)
        }
        app.navigationBars["Add-ons"].buttons.firstMatch.tap()
        tap("Done")
        XCTAssertFalse(app.buttons["camera.gimbal"].exists)
    }

    func testConnectionNavigation() {
        tap("Connect")
        for (link, title) in [("Connect an AI app", "AI apps"), ("Manage access", "Manage access")] {
            tap(link)
            let page = app.navigationBars[title]
            XCTAssertTrue(page.waitForExistence(timeout: 3))
            page.buttons.firstMatch.tap()
        }
        tap("Pair browser")
        XCTAssertTrue(app.navigationBars["Pair browser"].waitForExistence(timeout: 4))
        tap("Cancel")
        tap("Done")
        tap("Settings")
        reveal(app.buttons["Manual connection"])
        tap("Manual connection")
        XCTAssertTrue(app.staticTexts["MCP server addresses"].waitForExistence(timeout: 4))
        app.navigationBars["Manual connection"].buttons.firstMatch.tap()
        tap("Done")
        let shutter = app.buttons["Video mode"].isSelected ? app.buttons["Record"] : app.buttons["Take photo"]
        XCTAssertTrue(shutter.wait(for: \.isEnabled, toEqual: true, timeout: 6))
    }

    func testCameraOpens() {
        XCTAssertTrue(app.buttons["Photo mode"].exists)
        XCTAssertTrue(app.buttons["Video mode"].exists)
        inspect("Camera")
        tap("Monitor tools")
        inspect("Tools")
        tap("Close controls")
        tap("Exposure")
        inspect("Exposure")
        tap("Close controls")
        tap("Capture format")
        inspect("Format")
        tap("Done")
        tap("Settings")
        inspect("Settings")
        tap("Done")
    }
    /// Run on the paired iPhone 17 Pro with the 4× telephoto and 8× sensor crop. Skipped on phones
    /// without that telephoto (an iPhone 13 has 0.5×, 1× and the 2× crop only).
    func testEightTimesZoom() throws {
        try XCTSkipUnless(app.buttons["4× lens"].exists || app.buttons["8× lens"].exists, "No 4× telephoto on this iPhone")
        let wasVideo = app.buttons["Video mode"].isSelected
        let front = app.buttons["Flip camera"].value as? String == "Front"
        if front { tap("Flip camera") }
        for mode in ["Photo mode", "Video mode"] {
            tap(mode)
            let eight = app.buttons["8× lens"]
            XCTAssertTrue(eight.waitForExistence(timeout: 4))
            XCTAssertTrue(eight.isHittable)
            XCTAssertLessThanOrEqual(eight.frame.maxX, app.buttons["Show entire frame"].frame.minX)
            tap("4× lens")
            tap("8× lens")
            XCTAssertTrue(eight.isSelected)
            XCTAssertFalse(app.buttons["4× lens"].isSelected)
            inspect("EightTimes")
            tap("1× lens")
            XCTAssertTrue(app.buttons["1× lens"].isSelected)
        }
        tap("Flip camera")
        XCTAssertFalse(app.buttons["8× lens"].exists)
        if !front { tap("Flip camera") }
        if !wasVideo { tap("Photo mode") }
    }

    func testPhotoAndLenses() {
        let wasVideo = app.buttons["Video mode"].isSelected
        let side = app.buttons["Flip camera"].value as? String
        tap("Photo mode")
        tap("2× lens")
        XCTAssertTrue(app.buttons["2× lens"].isSelected)
        tap("1× lens")
        tap("Flip camera")
        XCTAssertNotEqual(app.buttons["Flip camera"].value as? String, side)
        tap("Flip camera")
        XCTAssertEqual(app.buttons["Flip camera"].value as? String, side)
        inspect("Photo")
        tap("Take photo")
        XCTAssertTrue(app.staticTexts["Photo saved"].waitForExistence(timeout: 10))
        tap("Last capture")
        XCTAssertTrue(app.staticTexts["Photo saved"].firstMatch.exists)
        tap("Done")
        if wasVideo { tap("Video mode") }
    }

    func testRecordingAndMarkers() {
        let wasVideo = app.buttons["Video mode"].isSelected
        tap("Video mode")
        tap("Record")
        XCTAssertTrue(app.buttons["Stop recording"].waitForExistence(timeout: 5))
        tap("Add marker")
        inspect("Recording")
        tap("Take photo while recording")
        let savedStill = app.staticTexts["Photo saved"].waitForExistence(timeout: 6)
        tap("Stop recording")
        XCTAssertTrue(savedStill, "Taking a still should leave video recording active")
        XCTAssertTrue(app.staticTexts["Video saved"].waitForExistence(timeout: 10))
        tap("Last capture")
        inspect("Review")
        let marker = app.descendants(matching: .any)["marker-0"].firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 3))
        XCTAssertEqual(marker.label, "Marker 1")
        XCTAssertTrue(marker.isHittable)
        tap("Done")
        if !wasVideo { tap("Photo mode") }
    }

    func testDials() {
        let front = app.buttons["Flip camera"].value as? String == "Front"
        if front { tap("Flip camera") }
        tap("ISO")
        tap("Use ISO priority")
        app.sliders["ISO"].adjust(toNormalizedSliderPosition: 0.45)
        tap("Shutter")
        tap("Use shutter priority")
        app.sliders["Speed"].adjust(toNormalizedSliderPosition: 0.6)
        if app.buttons["180°"].exists { tap("180°") }
        tap("Exposure")
        tap("Manual")
        tap("Auto")
        tap("Exposure compensation")
        app.sliders["EV"].adjust(toNormalizedSliderPosition: 0.55)
        tap("Reset")
        tap("Focus")
        tap("Manual focus")
        app.sliders["Distance"].adjust(toNormalizedSliderPosition: 0.5)
        tap("Pull · 2s")
        tap("Auto focus")
        tap("White balance")
        tap("Lock WB")
        app.sliders["Temp"].adjust(toNormalizedSliderPosition: 0.4)
        app.sliders["Tint"].adjust(toNormalizedSliderPosition: 0.55)
        inspect("White")
        tap("Auto WB")
        tap("Close controls")
        if front { tap("Flip camera") }
    }

    func testMonitorDismissalAndRelaunch() {
        let grid = app.buttons["Grid"]
        tap("Monitor tools")
        XCTAssertTrue(grid.waitForExistence(timeout: 3))
        XCTAssertFalse(app.staticTexts["Only visible on this iPhone."].exists)
        let wasOn = grid.isSelected
        tap("Grid")
        XCTAssertTrue(grid.waitForNonExistence(timeout: 2))

        app.terminate()
        app.launch()
        XCTAssertTrue(app.buttons["1× lens"].waitForExistence(timeout: 10))
        tap("Monitor tools")
        XCTAssertTrue(grid.waitForExistence(timeout: 3))
        XCTAssertNotEqual(grid.isSelected, wasOn)
        tap("Grid")
        XCTAssertTrue(grid.waitForNonExistence(timeout: 2))
        tap("Monitor tools")
        XCTAssertEqual(grid.isSelected, wasOn)
        XCTAssertTrue(grid.waitForNonExistence(timeout: 7))
    }

    func testMonitorChoices() {
        tap("Monitor tools")
        let modes = ["Histogram", "Zebras", "Peaking", "False color", "Waveform"]
        let initial = modes.first { app.buttons[$0].isSelected }
        for label in ["Level", "Loupe"] {
            let previous = app.buttons[label].isSelected
            tap(label)
            XCTAssertTrue(app.buttons[label].waitForNonExistence(timeout: 2))
            tap("Monitor tools")
            XCTAssertNotEqual(app.buttons[label].isSelected, previous)
            tap(label)
            tap("Monitor tools")
        }
        for label in modes {
            tap(label)
            if label == "Zebras" || label == "Peaking" {
                let slider = label == "Zebras" ? "Zebra threshold" : "Peaking sensitivity"
                XCTAssertTrue(app.sliders[slider].isHittable)
            } else {
                XCTAssertTrue(app.buttons[label].waitForNonExistence(timeout: 2))
                tap("Monitor tools")
            }
            if label != "Histogram" { XCTAssertTrue(app.buttons[label].isSelected) }
        }
        inspect("Monitor")
        if initial != "Waveform" { tap(initial ?? "Waveform") }
        if app.buttons["Close controls"].exists { tap("Close controls") }
    }

    func testMonitoringAndSheets() {
        tap("Presets")
        inspect("Presets")
        tap("Done")
        let wasVideo = app.buttons["Video mode"].isSelected
        if !wasVideo { tap("Video mode") }
        tap("Slate")
        inspect("Slate")
        tap("Cancel")
        tap("Audio settings")
        tap("Done")
        if !wasVideo { tap("Photo mode") }
        tap("Connect")
        tap("Done")
        tap("Settings")
        XCTAssertTrue(app.navigationBars["CameraMCP"].exists)
        tap("Done")
    }

    func testFramingAndFocusLock() {
        let front = app.buttons["Flip camera"].value as? String == "Front"
        if front { tap("Flip camera") }
        let fit = app.buttons["Show entire frame"].isSelected
        tap("Show entire frame")
        XCTAssertNotEqual(app.buttons["Show entire frame"].isSelected, fit)
        inspect("Zoom")
        tap("Show entire frame")
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42))
        center.tap()
        center.press(forDuration: 1)
        tap("AE/AF LOCK")
        XCTAssertFalse(app.buttons["AE/AF LOCK"].exists)
        if app.buttons["Torch"].exists {
            tap("Torch")
            XCTAssertTrue(app.buttons["Torch"].isSelected)
            tap("Torch")
            XCTAssertFalse(app.buttons["Torch"].isSelected)
        }
        if front { tap("Flip camera") }
    }

    func testPresetRoundTrip() {
        let name = "UITest-" + String(UUID().uuidString.prefix(5))
        tap("Presets")
        let input = app.textFields["Preset name"]
        input.tap()
        input.typeText(name)
        tap("Save current settings")
        tap("Done")
        tap("2× lens")
        tap("Presets")
        tap(name)
        XCTAssertTrue(app.navigationBars["Presets"].waitForNonExistence(timeout: 10))
        XCTAssertTrue(app.buttons["1× lens"].isSelected)
        tap("Presets")
        tap("Delete " + name)
        tap("Delete")
        XCTAssertTrue(app.buttons[name].waitForNonExistence(timeout: 3))
        tap("Done")
    }

    func testFacePriorityAndWhiteBalance() {
        tap("Focus")
        tap("Faces · Auto")
        tap("Off")
        tap("Faces · Off")
        tap("Auto")
        XCTAssertTrue(app.buttons["Faces · Auto"].waitForExistence(timeout: 3))
        tap("White balance")
        tap("Light source")
        tap("Daylight")
        XCTAssertTrue(app.buttons["Auto WB"].waitForExistence(timeout: 4))
        tap("Sample gray card")
        // A valid neutral patch depends on the scene. Check that sampling ends
        // and control returns to the user, then restore automatic white balance.
        XCTAssertTrue(app.buttons["Sample gray card"].waitForExistence(timeout: 6))
        tap("Auto WB")
        XCTAssertTrue(app.buttons["Lock WB"].exists)
        tap("Close controls")
    }

    func testSlateAndSettingsNavigation() {
        let wasVideo = app.buttons["Video mode"].isSelected
        tap("Video mode")
        tap("Slate")
        tap("Save")
        XCTAssertTrue(app.navigationBars["Slate"].waitForNonExistence(timeout: 3))
        if !wasVideo { tap("Photo mode") }
        tap("Settings")
        for title in ["Add-ons", "Buttons & automations"] {
            tap(title)
            let page = app.navigationBars[title]
            XCTAssertTrue(page.waitForExistence(timeout: 3))
            page.buttons.firstMatch.tap()
            XCTAssertTrue(app.navigationBars["CameraMCP"].waitForExistence(timeout: 3))
        }
        tap("Done")
    }

    func testPhotoSettings() {
        let video = app.buttons["Video mode"].isSelected
        tap("Photo mode")
        if app.buttons["Flash"].exists {
            tap("Flash")
            tap("Auto")
            tap("Flash")
            tap("Off")
        }
        tap("Capture format")
        inspect("Format")
        choose("photo.file", "JPEG")
        choose("photo.file", "HEIF")
        choose("photo.priority", "Speed")
        choose("photo.priority", "Balanced")
        tap("Done")
        if video { tap("Video mode") }
    }

    /// Paired iPhone with a 48 MP main lens and 12 MP front camera. Skipped on a 12 MP phone
    /// (iPhone 13), after checking it offers no 24 or 48 MP.
    func testPhotoResolutionsFollowCamera() throws {
        let video = app.buttons["Video mode"].isSelected
        let front = app.buttons["Flip camera"].value as? String == "Front"
        tap("Photo mode")
        if front { tap("Flip camera") }
        tap("1× lens")
        // Begin with automatic focus and exposure on the combined camera.
        tap("Capture format")
        let high = app.buttons["48 MP"]
        let low = app.buttons["12 MP"]
        if !high.waitForExistence(timeout: 5) {
            XCTAssertFalse(app.buttons["24 MP"].exists)
            tap("Done")
            if front { tap("Flip camera") }
            if video { tap("Video mode") }
            throw XCTSkip("No 48 MP camera on this iPhone")
        }
        reveal(high)
        XCTAssertTrue(low.isSelected)
        XCTAssertFalse(app.buttons["24 MP"].exists)
        inspect("RearResolution")
        tap("48 MP")
        XCTAssertTrue(high.wait(for: \.isSelected, toEqual: true, timeout: 6))
        inspect("Rear48")
        tap("Done")
        let format = app.buttons["Capture format"]
        XCTAssertTrue((format.value as? String)?.contains("48 MP") == true)
        tap("Video mode")
        tap("Photo mode")
        XCTAssertTrue((format.value as? String)?.contains("48 MP") == true)
        tap("Flip camera")
        XCTAssertEqual(app.buttons["Flip camera"].value as? String, "Front")
        XCTAssertTrue((format.value as? String)?.contains("12 MP") == true)
        tap("Capture format")
        XCTAssertTrue(app.buttons["photo.file"].waitForExistence(timeout: 5))
        inspect("FrontResolution")
        XCTAssertFalse(high.exists)
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS '48 MP'")).firstMatch.exists)
        tap("Done")
        tap("Flip camera")
        XCTAssertTrue((format.value as? String)?.contains("48 MP") == true)
        tap("Capture format")
        XCTAssertTrue(low.waitForExistence(timeout: 5))
        reveal(low)
        tap("12 MP")
        XCTAssertTrue(low.wait(for: \.isSelected, toEqual: true, timeout: 6))
        XCTAssertTrue(high.exists)
        tap("Done")
        XCTAssertTrue((format.value as? String)?.contains("12 MP") == true)
        if front { tap("Flip camera") }
        if video { tap("Video mode") }
    }

    func testColorAspectAndMicrophone() {
        let wasVideo = app.buttons["Video mode"].isSelected
        tap("Video mode")
        tap("Capture format")
        for (id, option, original) in [("video.aspect", "4:3", "16:9"), ("video.color", "HDR (HLG)", "SDR")] {
            let picker = app.buttons[id]
            picker.tap()
            tap(option)
            // Open gate and HDR depend on the lens and frame rate.
            if app.alerts["Setting unavailable"].waitForExistence(timeout: 2) {
                tap("OK")
            } else {
                XCTAssertTrue(picker.wait(for: \.isHittable, toEqual: true, timeout: 6))
                XCTAssertTrue(picker.label.contains(option) || picker.value as? String == option)
                choose(id, original)
            }
        }
        tap("Done")
        tap("Audio settings")
        let input = app.buttons["audio.input"]
        XCTAssertTrue(input.wait(for: \.isHittable, toEqual: true, timeout: 4))
        if input.label.contains("Automatic") || input.value as? String == "Automatic" {
            choose("audio.input", "Built-in")
            choose("audio.input", "Automatic")
        }
        tap("Done")
        if !wasVideo { tap("Photo mode") }
    }

    /// iPhone 13 finding (2026-12-13): 4K 60 was missing from the menu because the multi-lens
    /// camera stops at 4K 30 there; the main lens alone records it.
    func testFourKSixtyIsOffered() {
        let wasVideo = app.buttons["Video mode"].isSelected
        tap("Video mode")
        tap("Capture format")
        choose("video.format", "4K 60 fps")
        choose("video.format", "4K 30 fps")
        tap("Done")
        if !wasVideo { tap("Photo mode") }
    }

    func testVideoSettings() {
        let wasVideo = app.buttons["Video mode"].isSelected
        tap("Video mode")
        tap("Capture format")
        choose("video.format", "HD 30 fps")
        choose("video.format", "4K 30 fps")
        choose("video.codec", "H.264")
        choose("video.codec", "HEVC")
        choose("video.stabilization", "Standard")
        choose("video.stabilization", "Off")
        tap("Done")
        tap("Audio settings")
        let stereo = app.switches["Stereo"].firstMatch
        XCTAssertTrue(stereo.wait(for: \.isHittable, toEqual: true, timeout: 4))
        let original = stereo.value as? String
        stereo.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertNotEqual(stereo.value as? String, original)
        stereo.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)).tap()
        XCTAssertEqual(stereo.value as? String, original)
        tap("Done")
        if !wasVideo { tap("Photo mode") }
    }
}
