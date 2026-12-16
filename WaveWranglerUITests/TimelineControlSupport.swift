import XCTest

@MainActor
func focusEpisodeWorkspace(in app: XCUIApplication) {
    // AppKit puts the subtitle after an en dash in AX and in parentheses in the Window menu.
    let title = app.windows["ww.show.window"].title.components(separatedBy: " \u{2013} ")[0]
    app.menuBars.menuBarItems["Window"].click()
    let item = app.menuBars.menuItems.matching(NSPredicate(
        format: "identifier == %@ AND title BEGINSWITH %@", "makeKeyAndOrderFront:", title + " (")).element
    XCTAssertTrue(item.waitForExistence(timeout: 5), app.debugDescription)
    item.click()
}

@MainActor
func openTimelineMore(in app: XCUIApplication) {
    let overflow = app.scrollViews["ww.controlBar.overflow"]
    if !overflow.exists { app.buttons["ww.controlBar.more"].click() }
    XCTAssertTrue(overflow.waitForExistence(timeout: 5), app.debugDescription)
}

@MainActor
func closeTimelineMore(in app: XCUIApplication) {
    let overflow = app.scrollViews["ww.controlBar.overflow"]
    if overflow.exists {
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(overflow.waitForNonExistence(timeout: 5), app.debugDescription)
    }
}

@MainActor
func revealTimelineControl(_ element: XCUIElement, in app: XCUIApplication) -> Bool {
    closeTimelineMore(in: app)
    if !element.exists {
        openTimelineMore(in: app)
        guard element.exists else {
            closeTimelineMore(in: app)
            return false
        }
    }
    let identifier = element.identifier
    let isTimelineControl = (identifier.hasPrefix("alignment.waveforms.")
            && !identifier.hasPrefix("alignment.waveforms.track."))
        || identifier.hasPrefix("ww.controlBar.")
        || identifier.hasPrefix("ww.audioWorkspace.")
    if !isTimelineControl {
        closeTimelineMore(in: app)
        return element.exists && element.isHittable
    }
    if element.exists && element.isHittable { return true }
    openTimelineMore(in: app)
    if element.exists && element.isHittable { return true }
    closeTimelineMore(in: app)
    return false
}

@MainActor
func openTimelineAdd(in app: XCUIApplication) {
    let add = app.descendants(matching: .any)["ww.controlBar.add"]
    if !add.exists || !add.isHittable { openTimelineMore(in: app) }
    add.click()
}

@MainActor
func chooseAddAudio(in app: XCUIApplication) {
    openTimelineAdd(in: app)
    app.menuItems["ww.audioWorkspace.addAudio"].click()
}

@MainActor
func chooseAddRecordings(in app: XCUIApplication) {
    openTimelineAdd(in: app)
    app.menuItems["ww.audioWorkspace.add"].click()
}

@MainActor
func setTimelineFollowPlayhead(_ enabled: Bool, in app: XCUIApplication) {
    let button = app.buttons["alignment.waveforms.followPlayhead"]
    if button.exists {
        closeTimelineMore(in: app)
        if button.value as? String != (enabled ? "On" : "Off") { button.click() }
        XCTAssertEqual(button.value as? String, enabled ? "On" : "Off")
    } else {
        openTimelineMore(in: app)
        let checkbox = app.scrollViews["ww.controlBar.overflow"].checkBoxes["Follow Playhead"]
        if String(describing: checkbox.value ?? "") != (enabled ? "1" : "0") { checkbox.click() }
        XCTAssertEqual(String(describing: checkbox.value ?? ""), enabled ? "1" : "0")
        closeTimelineMore(in: app)
    }
}

@MainActor
func clickTimelineButton(_ identifier: String, in app: XCUIApplication) {
    closeTimelineMore(in: app)
    let primary = app.buttons[identifier]
    if primary.exists && primary.isHittable {
        primary.click()
    } else {
        openTimelineMore(in: app)
        app.scrollViews["ww.controlBar.overflow"].buttons[identifier].click()
    }
    closeTimelineMore(in: app)
}

@MainActor
func adjustTimelineSlider(_ identifier: String, to position: CGFloat, in app: XCUIApplication) {
    closeTimelineMore(in: app)
    let primary = app.sliders[identifier]
    if primary.exists && primary.isHittable {
        primary.adjust(toNormalizedSliderPosition: position)
    } else {
        openTimelineMore(in: app)
        app.scrollViews["ww.controlBar.overflow"].sliders[identifier].adjust(toNormalizedSliderPosition: position)
    }
    closeTimelineMore(in: app)
}

@MainActor
func playProductionMix(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
    let play = app.buttons.matching(NSPredicate(
        format: "identifier == %@ AND label == 'Play' AND enabled == true",
        "alignment.waveforms.transport.play")).firstMatch
    XCTAssertTrue(play.waitForExistence(timeout: 10) && play.isHittable, app.debugDescription, file: file, line: line)
    play.click()
    assertProductionMixPlaying(in: app, file: file, line: line)
}

@MainActor
func assertProductionMixPlaying(in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
    // Pause is also shown during preparation, before any audio has started.
    let playing = app.buttons.matching(NSPredicate(
        format: "identifier == %@ AND label == 'Pause' AND value BEGINSWITH %@",
        "alignment.waveforms.transport.play", "Playing the production mix")).firstMatch
    XCTAssertTrue(playing.waitForExistence(timeout: 15), app.debugDescription, file: file, line: line)
    XCTAssertFalse(app.descendants(matching: .any)["ww.controlBar.preview"].exists, file: file, line: line)
}

@MainActor
func timelineClockSeconds(_ field: XCUIElement) -> Double? {
    guard let value = field.value as? String else { return nil }
    let negative = value.hasPrefix("-")
    let parts = value.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        .split(separator: ":").compactMap { Double($0) }
    guard parts.count == 3 else { return nil }
    return (parts[0] * 3600 + parts[1] * 60 + parts[2]) * (negative ? -1 : 1)
}

@MainActor
func selectTimelineLayout(_ title: String, in app: XCUIApplication) {
    closeTimelineMore(in: app)
    let primary = app.popUpButtons["alignment.waveforms.layout"]
    let picker: XCUIElement
    if primary.exists && primary.isHittable {
        picker = primary
    } else {
        openTimelineMore(in: app)
        picker = app.scrollViews["ww.controlBar.overflow"].popUpButtons["alignment.waveforms.layout"]
    }
    XCTAssertTrue(picker.waitForExistence(timeout: 10) && picker.isHittable, app.debugDescription)
    picker.click()
    let option = picker.menuItems[title]
    XCTAssertTrue(option.waitForExistence(timeout: 3), app.debugDescription)
    option.click()
    let updated = app.popUpButtons["alignment.waveforms.layout"]
    if !updated.exists || !updated.isHittable {
        openTimelineMore(in: app)
    }
    let selected = app.popUpButtons["alignment.waveforms.layout"]
    XCTAssertTrue(selected.waitForExistence(timeout: 5))
    XCTAssertEqual(selected.value as? String, title)
    closeTimelineMore(in: app)
}
