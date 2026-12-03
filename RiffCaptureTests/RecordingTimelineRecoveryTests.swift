import XCTest
@testable import RiffCapture

final class RecordingTimelineRecoveryTests: XCTestCase {
    func testMixedMP4KeepsVideoAndInputCutsAndClipsShorterSource() throws {
        var timeline = RecordingTimeline.initial(selection: 2...8, hasAudio: true, hasBacking: true, sourceDuration: 10)
        let video = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(video.id, at: 3, linked: true)
        let later = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.sourceStart == 5 })
        try timeline.move(later.id, to: 8, linked: true)
        let original = timeline
        let mixed = try timeline.recoveredForMixedMP4(duration: 6.75, hasAudio: true)
        XCTAssertEqual(Set(mixed.clips.map(\.id)), Set(original.clips.filter { $0.track != .backing }.map(\.id)))
        XCTAssertEqual(mixed.clips.first { $0.id == video.id }, original.clips.first { $0.id == video.id })
        XCTAssertEqual(mixed.videoSourceTime(at: 8.5), 5.5)
        XCTAssertNil(mixed.videoSourceTime(at: 4))
        XCTAssertEqual(mixed.duration, 9.75)
        let rightPair = mixed.clips.filter { $0.start == 8 }
        XCTAssertEqual(Set(rightPair.map(\.track)), [.video, .guitar])
        XCTAssertTrue(rightPair.allSatisfy { $0.duration == 1.75 && $0.linkID == later.linkID })
        XCTAssertEqual(timeline, original)
    }

    func testSurvivingBackingCutsCanDriveMixWhenInputIsOutsideMP4() throws {
        var timeline = RecordingTimeline.initial(selection: 0...10, hasAudio: true, hasBacking: true)
        let guitar = try XCTUnwrap(timeline.clips.first { $0.track == .guitar })
        let backing = try XCTUnwrap(timeline.clips.first { $0.track == .backing })
        try timeline.trimStart(guitar.id, to: 8, linked: false)
        try timeline.move(backing.id, to: 2, linked: false)
        let mixed = try timeline.recoveredForMixedMP4(duration: 6, hasAudio: true)
        let audio = try XCTUnwrap(mixed.clips.first { $0.track == .guitar })
        XCTAssertEqual(audio.id, backing.id)
        XCTAssertEqual(audio.start, 2)
        XCTAssertEqual(audio.duration, 6)
        XCTAssertNil(audio.linkID)
        XCTAssertEqual(mixed.duration, 8)
        XCTAssertFalse(mixed.clips.contains { $0.id == guitar.id || $0.track == .backing })
    }

    func testSilentMP4RecoversOnlyVideoAndRejectsAnUnrecoverableEdit() throws {
        var timeline = RecordingTimeline.initial(selection: 3...7, hasAudio: true, hasBacking: true)
        let video = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.move(video.id, to: 1, linked: false)
        let silent = try timeline.recoveredForMixedMP4(duration: 6, hasAudio: false)
        XCTAssertEqual(silent.clips.count, 1)
        let picture = try XCTUnwrap(silent.clips.first)
        XCTAssertEqual(picture.id, video.id)
        XCTAssertEqual(picture.sourceStart, 3)
        XCTAssertEqual(picture.start, 1)
        XCTAssertEqual(picture.duration, 3)
        XCTAssertNil(picture.linkID)
        XCTAssertThrowsError(try timeline.recoveredForMixedMP4(duration: 2, hasAudio: true))
        try timeline.remove(video.id, linked: false)
        XCTAssertThrowsError(try timeline.recoveredForMixedMP4(duration: 7, hasAudio: false))
    }
}
