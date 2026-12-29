import XCTest

final class TimelineEditorUITests: XCTestCase {
    @MainActor
    func testSaveAndCopyErrorReport() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        let open = app.buttons["report.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        open.tap()
        app.buttons["report.close"].tap()
        open.tap()
        let field = app.descendants(matching: .any)["report.symptom"].firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("test observation")
        app.buttons["report.save"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["report.saved"].firstMatch.waitForExistence(timeout: 5))
        let copy = app.buttons["report.copy"]
        copy.tap()
        XCTAssertEqual(copy.label, "已复制")
        app.buttons["report.close"].tap()
        XCTAssertTrue(open.isHittable)
    }

    @MainActor
    func testMissingUSBInputHasCopyableDiagnosticsAndCannotRecord() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        let usb = app.buttons["USB 声卡"].firstMatch
        XCTAssertTrue(usb.waitForExistence(timeout: 12))
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: usb))
        let meter = app.descendants(matching: .any)["capture.usbInputMeter"].firstMatch
        XCTAssertFalse(meter.exists)
        usb.tap()
        XCTAssertTrue(meter.waitForExistence(timeout: 4))
        let diagnostics = app.buttons["capture.audioDiagnostics"].firstMatch
        XCTAssertTrue(diagnostics.waitForExistence(timeout: 4))
        diagnostics.tap()
        let status = app.staticTexts["audioDiagnostics.status"].firstMatch
        let report = app.descendants(matching: .any)["audioDiagnostics.report"].firstMatch
        XCTAssertTrue(report.waitForExistence(timeout: 8))
        let missingInput = NSPredicate(format: "label CONTAINS %@", "phase=failed\nstatus=未检测到 USB 音频输入")
        XCTAssertTrue(wait(for: missingInput, on: status, timeout: 30), status.label)
        for field in ["availableInputs=", "currentInputs=", "audio.capture.setActive(false,notifyOthers).ok"] {
            XCTAssertTrue(wait(for: NSPredicate(format: "label CONTAINS %@", field), on: report), field)
        }
        let copy = app.buttons["audioDiagnostics.copy"].firstMatch
        XCTAssertTrue(copy.isHittable)
        copy.tap()
        XCTAssertEqual(copy.label, "已复制")
        let attachment = XCTAttachment(string: status.label + "\n\n" + report.label)
        attachment.name = "USB-audio-no-device-simulator"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(wait(for: NSPredicate(format: "label CONTAINS %@", "phase=idle\nstatus="), on: status))
        app.buttons["audioDiagnostics.release"].tap()
        XCTAssertTrue(wait(for: NSPredicate(format: "label CONTAINS '手动暂停预览=true'"), on: status))
        app.buttons["audioDiagnostics.close"].tap()
        XCTAssertFalse(app.buttons["capture.record"].isEnabled)
        XCTAssertEqual(app.staticTexts["capture.status"].label, "已手动暂停预览")

        diagnostics.tap()
        app.buttons["audioDiagnostics.redetect"].tap()
        XCTAssertTrue(wait(for: missingInput, on: status, timeout: 30), status.label)
        app.buttons["audioDiagnostics.close"].tap()
        let inputStatus = app.staticTexts["capture.status"]
        let missingUSB = NSPredicate(format: "label == '请连接 USB 声卡'")
        XCTAssertTrue(wait(for: missingUSB, on: inputStatus), inputStatus.label)
        let preview = app.descendants(matching: .any)["capture.preview"].firstMatch
        XCTAssertFalse(preview.staticTexts.matching(missingUSB).firstMatch.exists)
        XCTAssertFalse(app.buttons["capture.record"].isEnabled)
        app.buttons["capture.tab.media"].tap()
        XCTAssertTrue(app.buttons["capture.redetectAudio"].isHittable)
        XCTAssertTrue(meter.exists)
        XCTAssertEqual(meter.value as? String, "等待 USB 输入采样")
        XCTAssertTrue(app.frame.contains(meter.frame))
        attachScreen("USB-input-meter-disconnected")
        app.buttons["capture.tab.source"].tap()
        app.buttons["麦克风测试"].tap()
        XCTAssertFalse(meter.exists)
        let usbInputError = app.staticTexts.matching(missingUSB).firstMatch
        XCTAssertTrue(wait(for: NSPredicate(format: "exists == false"), on: usbInputError))
    }

    @MainActor
    func testTempoPadValidatesAndRemembersBPM() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        let timing = app.buttons["capture.tab.timing"]
        XCTAssertTrue(timing.waitForExistence(timeout: 12))
        timing.tap()
        let tempo = app.buttons["capture.tempo"]
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: tempo))
        tempo.tap()
        let confirm = app.buttons["capture.tempo.confirm"]
        app.buttons["capture.tempo.3"].tap()
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["capture.tempo.0"].tap()
        XCTAssertTrue(confirm.isEnabled)
        app.buttons["capture.tempo.1"].tap()
        XCTAssertFalse(confirm.isEnabled)
        app.buttons["清空"].tap()
        for digit in ["1", "4", "8"] {
            app.buttons["capture.tempo." + digit].tap()
        }
        confirm.tap()
        XCTAssertEqual(tempo.label, "148 BPM")
        app.terminate()
        app.launch()
        XCTAssertTrue(timing.waitForExistence(timeout: 12))
        timing.tap()
        XCTAssertEqual(tempo.label, "148 BPM")
    }

    @MainActor
    func testRecordingSettingsKeepMainControlsVisible() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        let controls = app.descendants(matching: .any)
        let record = app.buttons["capture.record"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 12))
        let startingFrame = record.frame
        let settings = ["capture.tab.media", "capture.tab.timing", "capture.tab.source"]
        for name in settings {
            let tab = controls[name].firstMatch
            XCTAssertTrue(tab.isHittable)
            tab.tap()
            XCTAssertTrue(app.frame.contains(record.frame))
            XCTAssertEqual(record.frame.midY, startingFrame.midY, accuracy: 4)
            XCTAssertGreaterThanOrEqual(record.frame.height, 44)
            XCTAssertTrue(app.buttons["capture.library"].firstMatch.isHittable)
            let countIn = controls["capture.countIn"].firstMatch
            if name == "capture.tab.timing" {
                XCTAssertTrue(countIn.waitForExistence(timeout: 3))
            } else {
                XCTAssertFalse(countIn.exists && countIn.isHittable)
            }
        }
        attachScreen("Capture-workspace")
        app.buttons["capture.library"].tap()
        XCTAssertTrue(app.buttons["编辑与导出"].waitForExistence(timeout: 8))
        attachScreen("Recording-library")
    }

    @MainActor
    func testReviewPlaybackReturnsToDecisionAndDiscardRequiresConfirmation() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        let review = app.buttons["review.play"]
        XCTAssertTrue(review.waitForExistence(timeout: 15))
        review.tap()
        let transport = app.buttons["playback.transport"]
        let close = app.buttons["playback.close"]
        XCTAssertTrue(transport.waitForExistence(timeout: 8))
        XCTAssertTrue(close.isHittable)
        XCTAssertFalse(transport.frame.intersects(close.frame))
        close.tap()
        XCTAssertTrue(review.waitForExistence(timeout: 8))
        app.buttons["review.discard"].tap()
        XCTAssertTrue(app.alerts.buttons["确认放弃"].isHittable)
        app.alerts.buttons["继续保留"].tap()
        app.buttons["review.save"].tap()
        XCTAssertTrue(wait(for: NSPredicate(format: "exists == false"), on: review))
    }

    @MainActor
    func testSelectedTrackOpensItsOwnVolumeSlider() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        try openEditor(app)
        let backing = clips("伴奏", in: app).firstMatch
        XCTAssertTrue(backing.waitForExistence(timeout: 8))
        backing.tap()
        app.buttons["timeline.volume"].tap()
        let volume = app.sliders["伴奏音量"]
        XCTAssertTrue(volume.waitForExistence(timeout: 4))
        XCTAssertFalse(app.sliders["演奏音量"].exists)
        let originalVolume = try XCTUnwrap(volume.value as? String)
        volume.adjust(toNormalizedSliderPosition: 0.25)
        let changedVolume = try XCTUnwrap(volume.value as? String)
        XCTAssertNotEqual(changedVolume, originalVolume)
        clips("演奏", in: app).firstMatch.tap()
        let input = app.sliders["演奏音量"]
        XCTAssertTrue(input.waitForExistence(timeout: 4))
        input.adjust(toNormalizedSliderPosition: 0.4)
        backing.tap()
        XCTAssertTrue(volume.waitForExistence(timeout: 4))
        XCTAssertEqual(volume.value as? String, changedVolume)
    }

    @MainActor
    func testSeparateSplitDragSaveAndRestore() throws {
        try exerciseEditor(scoreOnly: false)
    }

    @MainActor
    func testScoreResizeSaveAndRestore() throws {
        try exerciseEditor(scoreOnly: true)
    }

    @MainActor
    private func exerciseEditor(scoreOnly: Bool) throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launch()
        try openEditor(app)

        let audioTab = app.buttons["editor.audio.tab"]
        let scoreTab = app.buttons["editor.score.tab"]
        let clipTab = app.buttons["editor.clip.tab"]
        let gain = app.sliders["演奏音量"]
        XCTAssertTrue(audioTab.waitForExistence(timeout: 4))
        XCTAssertFalse(gain.exists)
        audioTab.tap()
        XCTAssertTrue(gain.waitForExistence(timeout: 4))
        XCTAssertTrue(gain.isHittable)
        XCTAssertFalse(app.switches["叠加滚动谱面"].firstMatch.exists)
        scoreTab.tap()
        XCTAssertFalse(gain.exists)

        let overlaySwitch = app.switches["叠加滚动谱面"].firstMatch
        XCTAssertTrue(overlaySwitch.waitForExistence(timeout: 10))
        XCTAssertEqual(overlaySwitch.value as? String, "1")
        let strip = app.buttons["scoreOverlay.move"]
        XCTAssertTrue(strip.waitForExistence(timeout: 10))
        let visibleBars = app.staticTexts["scoreOverlay.bars.value"]
        XCTAssertEqual(visibleBars.label, "4")
        let picture = app.descendants(matching: .any)["editor.preview.picture"].firstMatch
        let expand = app.buttons["editor.preview.expand"]
        XCTAssertGreaterThanOrEqual(expand.frame.width, 44)
        XCTAssertGreaterThanOrEqual(expand.frame.height, 44)
        let time = app.staticTexts["timeline.time"]
        let position = time.label
        let regularHeight = picture.frame.height
        expand.tap()
        XCTAssertGreaterThan(picture.frame.height, regularHeight + 30)
        XCTAssertEqual(time.label, position)
        let hiddenTimeline = app.descendants(matching: .any)["timeline.surface"].firstMatch
        XCTAssertFalse(hiddenTimeline.exists && hiddenTimeline.isHittable)
        // The score tab already selected the strip. Drag at the visible handle centers
        // without asking XCTest to scroll the fixed video canvas into view.
        func centerPoint(_ element: XCUIElement) -> XCUICoordinate {
            let frame = element.frame
            return app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        }
        let originalWidth = strip.frame.width
        for corner in ["topLeft", "bottomRight", "bottomLeft", "topRight"] {
            let handle = app.buttons["scoreOverlay.resize." + corner]
            XCTAssertTrue(handle.waitForExistence(timeout: 3))
            let before = strip.frame.width
            let point = centerPoint(handle)
            let dx: CGFloat = corner.hasSuffix("Left") ? 45 : -45
            point.press(forDuration: 0.15, thenDragTo: point.withOffset(CGVector(dx: dx, dy: 0)))
            XCTAssertLessThan(strip.frame.width, before - 15)
        }
        let reducedWidth = strip.frame.width
        let originalStripHeight = strip.frame.height
        let fewer = app.buttons["scoreOverlay.bars.decrease"]
        let more = app.buttons["scoreOverlay.bars.increase"]
        fewer.tap()
        XCTAssertEqual(visibleBars.label, "3")
        fewer.tap()
        XCTAssertEqual(visibleBars.label, "2")
        more.tap()
        XCTAssertEqual(visibleBars.label, "3")
        fewer.tap()
        XCTAssertEqual(visibleBars.label, "2")
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: app.buttons["timeline.play"]))
        XCTAssertEqual(strip.frame.width, reducedWidth, accuracy: 3)
        XCTAssertGreaterThan(strip.frame.height, originalStripHeight + 4)
        let resizePoint = centerPoint(app.buttons["scoreOverlay.resize.topRight"])
        resizePoint.press(forDuration: 0.15, thenDragTo: resizePoint.withOffset(CGVector(dx: 45, dy: 0)))
        XCTAssertGreaterThan(strip.frame.width, reducedWidth + 15)
        XCTAssertLessThan(strip.frame.width, originalWidth)
        XCTAssertEqual(visibleBars.label, "2")
        let gripPoint = centerPoint(strip)
        // The bottom may be clipped after changing density. Track the visible top edge.
        let originalY = strip.frame.minY
        gripPoint.press(forDuration: 0.15, thenDragTo: gripPoint.withOffset(CGVector(dx: 0, dy: -85)))
        XCTAssertLessThan(strip.frame.minY, originalY - 40)
        attachScreen("Score-expanded-editor")
        let showScore = app.buttons["editor.preview.toggleScore"]
        showScore.tap()
        XCTAssertEqual(showScore.label, "显示谱面")
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: app.buttons["timeline.play"]))
        XCTAssertFalse(strip.exists)
        attachScreen("Score-expanded-hidden")
        showScore.tap()
        XCTAssertEqual(showScore.label, "隐藏谱面")
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: app.buttons["timeline.play"]))
        expand.tap()
        XCTAssertEqual(time.label, position)
        XCTAssertTrue(overlaySwitch.waitForExistence(timeout: 4))
        expand.tap()
        XCTAssertEqual(expand.label, "收起预览")
        expand.tap()
        XCTAssertTrue(overlaySwitch.waitForExistence(timeout: 4))
        clipTab.tap()
        XCTAssertTrue(wait(for: NSPredicate(format: "exists == true"), on: strip))
        let savedFrame = strip.frame
        if scoreOnly {
            app.buttons["保存编辑版"].tap()
            XCTAssertTrue(app.buttons["回放编辑版"].waitForExistence(timeout: 45))
            app.terminate()
            app.launch()
            try openEditor(app)
            XCTAssertTrue(strip.waitForExistence(timeout: 8))
            XCTAssertEqual(strip.frame.width, savedFrame.width, accuracy: 4)
            XCTAssertEqual(strip.frame.midY, savedFrame.midY, accuracy: 4)
            scoreTab.tap()
            XCTAssertEqual(visibleBars.label, "2")
            return
        }

        let video = clips("画面", in: app)
        let guitar = clips("演奏", in: app)
        let backing = clips("伴奏", in: app)
        XCTAssertEqual(video.count, 1)
        XCTAssertEqual(guitar.count, 1)
        XCTAssertEqual(backing.count, 1)
        guitar.element(boundBy: 0).tap()
        let initialClips = [video, guitar, backing].map { $0.element(boundBy: 0).label }
        let surface = app.descendants(matching: .any)["timeline.surface"].firstMatch
        let zoomOut = app.buttons["缩小时间线"]
        XCTAssertEqual(zoomOut.value as? String, "100%")
        surface.pinch(withScale: 1.65, velocity: 1.2)
        XCTAssertTrue(zoomOut.isEnabled)
        XCTAssertEqual([video, guitar, backing].map { $0.element(boundBy: 0).label }, initialClips)
        // XCTest synthesizes a pinch on the actual device surface. Its requested scale
        // is not the measured ending zoom. Each minus tap must halve it down to fit.
        var percent = try zoomPercent(zoomOut)
        XCTAssertGreaterThan(percent, 100)
        for _ in 0..<5 where zoomOut.isEnabled {
            let expected = max(100, Double(percent) / 2)
            zoomOut.tap()
            percent = try zoomPercent(zoomOut)
            XCTAssertEqual(Double(percent), expected, accuracy: 1)
        }
        XCTAssertEqual(percent, 100)
        XCTAssertFalse(zoomOut.isEnabled)
        video.element(boundBy: 0).tap()
        app.descendants(matching: .any)["timeline.trim.start"].firstMatch.tap()
        app.buttons["分离音画"].tap()
        XCTAssertTrue(app.buttons["独立编辑"].exists)

        let split = app.buttons["分割"]
        XCTAssertFalse(split.isEnabled)
        // Drag the media underneath the center line, starting at project time zero.
        let ruler = app.descendants(matching: .any)["timeline.ruler"].firstMatch
        let playhead = app.descendants(matching: .any)["timeline.playhead"].firstMatch
        XCTAssertTrue(ruler.exists && playhead.exists)
        XCTAssertEqual(playhead.frame.midX, surface.frame.midX, accuracy: 2)
        func rulerPoint(_ fraction: CGFloat) -> XCUICoordinate {
            ruler.coordinate(withNormalizedOffset: CGVector(dx: fraction, dy: 0.5))
        }
        rulerPoint(0.70).press(forDuration: 0.1, thenDragTo: rulerPoint(0.50))
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: split))
        XCTAssertEqual(playhead.frame.midX, surface.frame.midX, accuracy: 2)
        split.tap()
        XCTAssertTrue(wait(for: NSPredicate(format: "count == 2"), on: video))
        XCTAssertEqual(guitar.count, 1)
        XCTAssertEqual(backing.count, 1)
        app.buttons["timeline.undo"].tap()
        XCTAssertTrue(wait(for: NSPredicate(format: "count == 1"), on: video))
        app.buttons["timeline.redo"].tap()
        XCTAssertTrue(wait(for: NSPredicate(format: "count == 2"), on: video))

        let initialOrder = video.allElementsBoundByIndex.sorted { $0.frame.midX < $1.frame.midX }
        let left = app.buttons[initialOrder[0].identifier]
        let right = app.buttons[initialOrder[1].identifier]
        let audioLabels = [guitar, backing].map { $0.element(boundBy: 0).label }
        let pick = right.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let cross = left.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        pick.tap()
        pick.press(forDuration: 0.12, thenDragTo: cross)
        XCTAssertLessThan(right.frame.midX, left.frame.midX)
        XCTAssertEqual([guitar, backing].map { $0.element(boundBy: 0).label }, audioLabels)
        app.buttons["timeline.undo"].tap()
        XCTAssertLessThan(left.frame.midX, right.frame.midX)
        let oldLabel = right.label
        let grip = right.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.tap()
        grip.press(forDuration: 0.1, thenDragTo: grip.withOffset(CGVector(dx: app.frame.width * 0.05, dy: 0)))
        XCTAssertTrue(wait(for: NSPredicate(format: "count == 0"), on: video.matching(NSPredicate(format: "label == %@", oldLabel))))
        let movingHead = app.descendants(matching: .any)["timeline.trim.start"].firstMatch
        let movingTail = app.descendants(matching: .any)["timeline.trim.end"].firstMatch
        XCTAssertTrue(movingHead.isHittable && movingTail.isHittable)
        let oldHead = movingHead.frame.midX
        let headPoint = movingHead.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        headPoint.press(forDuration: 0.1, thenDragTo: headPoint.withOffset(CGVector(dx: surface.frame.width * 0.07, dy: 0)))
        XCTAssertGreaterThan(movingHead.frame.midX, oldHead + 15)
        let oldTail = movingTail.frame.midX
        let tailPoint = movingTail.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        tailPoint.press(forDuration: 0.1, thenDragTo: tailPoint.withOffset(CGVector(dx: -surface.frame.width * 0.12, dy: 0)))
        XCTAssertLessThan(movingTail.frame.midX, oldTail - 15)

        // At a zoomed scale, sliding the ruler pans the material under the playhead.
        app.buttons["放大时间线"].tap()
        let beforePan = time.label
        rulerPoint(0.35).press(forDuration: 0.1, thenDragTo: rulerPoint(0.70))
        XCTAssertTrue(wait(for: NSPredicate(format: "label != %@", beforePan), on: time))
        app.buttons["缩小时间线"].tap()
        let labels = Set(video.allElementsBoundByIndex.map(\.label))
        XCTAssertEqual(labels.count, 2)
        XCTAssertEqual(guitar.count, 1)
        XCTAssertEqual(backing.count, 1)
        let save = app.buttons["保存编辑版"]
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: save))
        // XCTest stores the iPad display buffer in its native portrait orientation.
        XCTAssertGreaterThan(app.frame.width, app.frame.height)
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = "Timeline-editor-landscape"
        attachment.lifetime = .keepAlways
        add(attachment)

        save.tap()
        XCTAssertTrue(app.buttons["回放编辑版"].waitForExistence(timeout: 45))
        app.terminate()
        app.launch()
        try openEditor(app)
        XCTAssertTrue(app.buttons["独立编辑"].exists)
        XCTAssertTrue(strip.waitForExistence(timeout: 8))
        XCTAssertEqual(strip.frame.width, savedFrame.width, accuracy: 4)
        XCTAssertEqual(strip.frame.midY, savedFrame.midY, accuracy: 4)
        scoreTab.tap()
        XCTAssertEqual(visibleBars.label, "2")
        clipTab.tap()
        XCTAssertEqual(Set(clips("画面", in: app).allElementsBoundByIndex.map(\.label)), labels)
        XCTAssertEqual(clips("演奏", in: app).count, 1)
        XCTAssertEqual(clips("伴奏", in: app).count, 1)
    }

    @MainActor
    private func attachScreen(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    @MainActor
    private func zoomPercent(_ button: XCUIElement) throws -> Int {
        let text = try XCTUnwrap(button.value as? String)
        return try XCTUnwrap(Int(text.filter(\.isNumber)), "Unexpected time scale: \(text)")
    }

    @MainActor
    private func openEditor(_ app: XCUIApplication) throws {
        let library = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "录制列表")).firstMatch
        XCTAssertTrue(library.waitForExistence(timeout: 15))
        library.tap()
        XCTAssertTrue(app.staticTexts["时间线 UI 测试 · USB"].waitForExistence(timeout: 8))
        let edit = app.buttons["编辑与导出"]
        XCTAssertTrue(edit.exists)
        edit.tap()
        let save = app.buttons["保存编辑版"]
        XCTAssertTrue(save.waitForExistence(timeout: 10))
        XCTAssertTrue(wait(for: NSPredicate(format: "enabled == true"), on: save))
    }

    @MainActor
    private func clips(_ track: String, in app: XCUIApplication) -> XCUIElementQuery {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", track + "，从 "))
    }

    private func wait(for predicate: NSPredicate, on object: Any, timeout: TimeInterval = 10) -> Bool {
        let ready = XCTNSPredicateExpectation(predicate: predicate, object: object)
        return XCTWaiter.wait(for: [ready], timeout: timeout) == .completed
    }
}
