import XCTest
@testable import RiffCapture

final class RecordingTimelineTests: XCTestCase {
    func testDraggingAcrossMidpointSwapsTouchingPicturesAndLinkedAudioWithoutChangingSources() throws {
        var timeline = RecordingTimeline.initial(selection: 0...6, hasAudio: true, hasBacking: true)
        let first = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(first.id, at: 2, linked: true)
        let second = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 2 })
        let beforeCrossing = try timeline.dragged(second.id, edge: nil, to: -0.95, linked: true, playhead: 0, snapTolerance: 0.02)
        XCTAssertEqual(beforeCrossing.timeline, timeline)
        let swapped = try timeline.dragged(second.id, edge: nil, to: -1.05, linked: true, playhead: 0, snapTolerance: 0.02).timeline
        let ordered = swapped.clips.filter { $0.track == .video }.sorted { $0.start < $1.start }
        XCTAssertEqual(ordered.map(\.id), [second.id, first.id])
        XCTAssertEqual(ordered.map(\.start), [0, 4])
        XCTAssertEqual(ordered.map(\.duration), [4, 2])
        XCTAssertEqual(ordered.map(\.sourceStart), [2, 0])
        XCTAssertEqual(ordered.compactMap { swapped.partner(of: $0)?.start }, [0, 4])
        XCTAssertEqual(swapped.clips.first { $0.track == .backing }, timeline.clips.first { $0.track == .backing })
        XCTAssertEqual(swapped.duration, timeline.duration)
        XCTAssertEqual(try swapped.dragged(second.id, edge: nil, to: 3.1, linked: true, playhead: 0, snapTolerance: 0.02).timeline, timeline)

        let independent = try timeline.dragged(second.id, edge: nil, to: -1.05, linked: false, playhead: 0, snapTolerance: 0.02).timeline
        for old in timeline.clips where old.track == .guitar {
            let sameInput = try XCTUnwrap(independent.clips.first { $0.id == old.id })
            XCTAssertEqual(sameInput.start, old.start)
            XCTAssertEqual(sameInput.sourceStart, old.sourceStart)
            XCTAssertEqual(sameInput.duration, old.duration)
            XCTAssertNil(sameInput.linkID)
        }
    }

    func testReorderThatWouldOverlapAnOffsetInputLeavesAllClipsUntouched() throws {
        var timeline = RecordingTimeline.initial(selection: 0...6, hasAudio: true, hasBacking: false)
        let first = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(first.id, at: 3, linked: true)
        let second = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 3 })
        let audio = try XCTUnwrap(timeline.partner(of: second))
        try timeline.move(audio.id, to: 6, linked: false)
        try timeline.pair(second.id, with: audio.id)
        let old = timeline
        XCTAssertThrowsError(try timeline.dragged(second.id, edge: nil, to: -0.1, linked: true, playhead: 0, snapTolerance: 0.02))
        XCTAssertEqual(timeline, old)
    }

    func testTrimHandlesSnapAndStopAtNeighborAndSourceBounds() throws {
        var timeline = RecordingTimeline.initial(selection: 0...10, hasAudio: true, hasBacking: false)
        let video = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(video.id, at: 3, linked: true)
        let right = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 3 })
        let trim = try timeline.dragged(right.id, edge: .start, to: 4.04, linked: true, playhead: 4, snapTolerance: 0.08)
        XCTAssertEqual(trim.guide, 4)
        let trimmed = try XCTUnwrap(trim.timeline.clips.first { $0.id == right.id })
        XCTAssertEqual(trimmed.start, 4)
        XCTAssertEqual(trimmed.sourceStart, 4)
        XCTAssertEqual(trim.timeline.partner(of: trimmed)?.duration, 6)
        XCTAssertEqual(right.start, 3)
        let expanded = try trim.timeline.dragged(right.id, edge: .start, to: 1, linked: true, playhead: 4, snapTolerance: 0.08)
        XCTAssertEqual(expanded.timeline, timeline)
        let overrun = try timeline.dragged(right.id, edge: .end, to: 12, linked: true, playhead: 4, snapTolerance: 0.08)
        XCTAssertEqual(overrun.timeline, timeline)
        let tiny = try timeline.dragged(right.id, edge: .end, to: 0, linked: true, playhead: 4, snapTolerance: 0.08)
        XCTAssertEqual(try XCTUnwrap(tiny.timeline.clips.first { $0.id == right.id }).duration, 1.0 / 60, accuracy: 0.000001)
    }

    func testMoveSnapsItsTrailingEdgeAndReleasesOutsideTolerance() throws {
        var timeline = RecordingTimeline.initial(selection: 0...7, hasAudio: false, hasBacking: false)
        let first = try XCTUnwrap(timeline.clips.first)
        try timeline.split(first.id, at: 3, linked: false)
        let next = try XCTUnwrap(timeline.clips.first { $0.start == 3 })
        try timeline.move(next.id, to: 6, linked: false)
        let snapped = try timeline.dragged(first.id, edge: nil, to: 2.95, linked: false, playhead: 0, snapTolerance: 0.08)
        XCTAssertEqual(snapped.guide, 6)
        XCTAssertEqual(snapped.timeline.clips.first { $0.id == first.id }?.end, 6)
        let free = try timeline.dragged(first.id, edge: nil, to: 2.85, linked: false, playhead: 0, snapTolerance: 0.08)
        XCTAssertNil(free.guide)
        XCTAssertEqual(free.timeline.clips.first { $0.id == first.id }?.start, 2.85)
        XCTAssertThrowsError(try timeline.dragged(first.id, edge: nil, to: 4, linked: false, playhead: 0, snapTolerance: 0.08))
    }

    func testIndependentSplitAndReopenCannotDeleteTheWholeUncutAudio() throws {
        var timeline = RecordingTimeline.initial(selection: 0...10, hasAudio: true, hasBacking: false)
        let picture = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(picture.id, at: 4, linked: false)
        XCTAssertTrue(timeline.clips.allSatisfy { $0.linkID == nil })

        let saved = RecordingEdit(timeline: timeline, linkedEditing: false)
        let reopened = try JSONDecoder().decode(RecordingEdit.self, from: JSONEncoder().encode(saved))
        XCTAssertFalse(reopened.linkedEditing)
        var trimmed = try XCTUnwrap(reopened.timeline)
        try trimmed.remove(picture.id, linked: true)
        XCTAssertEqual(trimmed.clips.filter { $0.track == .guitar }.map(\.duration), [10])
        XCTAssertEqual(trimmed.clips.filter { $0.track == .video }.map(\.sourceStart), [4])

        // Earlier builds retained the old link on the left half and the whole audio track.
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
        var document = try XCTUnwrap(legacy["timeline"] as? [String: Any])
        var clips = try XCTUnwrap(document["clips"] as? [[String: Any]])
        let oldLink = UUID().uuidString
        for i in clips.indices where clips[i]["sourceStart"] as? Double == 0 { clips[i]["linkID"] = oldLink }
        document["clips"] = clips
        legacy["timeline"] = document
        legacy.removeValue(forKey: "linkedEditing")
        let migrated = try JSONDecoder().decode(RecordingEdit.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(migrated.linkedEditing)
        var migratedTimeline = try XCTUnwrap(migrated.timeline)
        try migratedTimeline.remove(picture.id, linked: true)
        XCTAssertEqual(migratedTimeline.clips.filter { $0.track == .guitar }.map(\.duration), [10])
    }

    func testExplicitPairOfSameMaterialKeepsRelativeSyncWhenSplitAtDifferentTimelinePositions() throws {
        var timeline = RecordingTimeline.initial(selection: 0...8, hasAudio: true, hasBacking: false)
        let video = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        let audio = try XCTUnwrap(timeline.clips.first { $0.track == .guitar })
        try timeline.move(audio.id, to: 1, linked: false)
        XCTAssertNil(timeline.partner(of: video))
        try timeline.pair(video.id, with: audio.id)
        try timeline.split(video.id, at: 3, linked: true)
        let rightVideo = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 3 })
        let rightAudio = try XCTUnwrap(timeline.partner(of: rightVideo))
        XCTAssertEqual(rightAudio.start, 4)
        XCTAssertEqual(rightAudio.sourceStart, rightVideo.sourceStart)
        XCTAssertEqual(rightAudio.duration, rightVideo.duration)
        XCTAssertThrowsError(try timeline.pair(video.id, with: rightAudio.id))
        try timeline.trimEnd(rightAudio.id, to: 7, linked: false)
        XCTAssertNil(timeline.partner(of: rightVideo))
        try timeline.remove(rightVideo.id, linked: true)
        XCTAssertEqual(timeline.clips.first { $0.id == rightAudio.id }?.duration, 3)
    }

    func testJoinSameTrackMovesPairedInputToTheEndOfThePrecedingPiece() throws {
        var timeline = RecordingTimeline.initial(selection: 0...9, hasAudio: true, hasBacking: false)
        let first = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(first.id, at: 3, linked: true)
        let middle = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 3 })
        try timeline.split(middle.id, at: 6, linked: true)
        let last = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 6 })
        try timeline.remove(middle.id, linked: true)
        try timeline.align(last.id, edge: .start, to: first.id, edge: .end, linked: true)
        let joined = try XCTUnwrap(timeline.clips.first { $0.id == last.id })
        XCTAssertEqual(joined.start, 3)
        XCTAssertEqual(joined.sourceStart, 6)
        XCTAssertEqual(timeline.partner(of: joined)?.start, 3)
        XCTAssertEqual(timeline.duration, 6)
    }

    func testLegacyTrimPersistsThroughLinkedSplitAndIndependentMove() throws {
        let old = RecordingEdit(startSeconds: 2, endSeconds: 8, guitarGain: 0.3, backingOffsetSeconds: -0.1)
        var timeline = RecordingTimeline.initial(selection: try old.selection(duration: 10),
            hasAudio: true, hasBacking: true, sourceDuration: 10)
        let videoID = try XCTUnwrap(timeline.clips.first { $0.track == .video }).id
        try timeline.split(videoID, at: 3, linked: true)
        let rightVideo = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 3 })
        let rightAudio = try XCTUnwrap(timeline.clips.first { $0.track == .guitar && $0.start == 3 })
        XCTAssertEqual(rightVideo.linkID, rightAudio.linkID)
        XCTAssertEqual(rightVideo.sourceStart, 5)
        XCTAssertEqual(timeline.clips.filter { $0.track == .backing }.count, 1)

        try timeline.move(rightVideo.id, to: 5, linked: true)
        try timeline.move(rightAudio.id, to: 6, linked: false)
        XCTAssertNil(timeline.videoSourceTime(at: 3))
        XCTAssertEqual(timeline.videoSourceTime(at: 6), 6)
        XCTAssertEqual(timeline.duration, 9)
        try timeline.align(rightAudio.id, edge: .end, to: rightVideo.id, edge: .end, linked: false)
        XCTAssertEqual(timeline.duration, 8)
        XCTAssertEqual(timeline.clips.first { $0.id == rightAudio.id }?.start, 5)
        var edited = old
        edited.timeline = timeline
        XCTAssertEqual(try JSONDecoder().decode(RecordingEdit.self, from: JSONEncoder().encode(edited)), edited)
    }

    func testTrimCropAndDeletionKeepMaterialTimeAndDoNotMoveOtherTracks() throws {
        var timeline = RecordingTimeline.initial(selection: 0...10, hasAudio: true, hasBacking: false)
        let video = try XCTUnwrap(timeline.clips.first { $0.track == .video }).id
        let guitar = try XCTUnwrap(timeline.clips.first { $0.track == .guitar }).id
        try timeline.trimStart(video, to: 2, linked: false)
        try timeline.trimEnd(video, to: 8, linked: false)
        XCTAssertNil(timeline.videoSourceTime(at: 1))
        XCTAssertNil(timeline.videoSourceTime(at: 8))
        XCTAssertEqual(timeline.duration, 10)
        try timeline.crop(to: 3...9)
        XCTAssertEqual(timeline.videoSourceTime(at: 1), 4)
        XCTAssertNil(timeline.videoSourceTime(at: 5))
        XCTAssertEqual(timeline.duration, 6)
        XCTAssertEqual(timeline.clips.first { $0.id == guitar }?.sourceStart, 3)
        try timeline.remove(video, linked: false)
        XCTAssertNil(timeline.videoSourceTime(at: 1))
        XCTAssertEqual(timeline.duration, 6)
        XCTAssertThrowsError(try timeline.remove(guitar, linked: false))
        XCTAssertEqual(timeline.clips.count, 1)
    }

    func testInvalidEditsLeaveAllTracksAsTheyWere() throws {
        var timeline = RecordingTimeline.initial(selection: 0...5, hasAudio: true, hasBacking: false)
        let first = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(first.id, at: 2, linked: true)
        let saved = timeline
        XCTAssertThrowsError(try timeline.move(first.id, to: 1, linked: true))
        XCTAssertThrowsError(try timeline.trimStart(first.id, to: -1, linked: false))
        XCTAssertThrowsError(try timeline.trimEnd(first.id, to: 6, linked: false))
        XCTAssertThrowsError(try timeline.split(first.id, at: 0, linked: false))
        XCTAssertThrowsError(try timeline.move(first.id, to: .infinity, linked: false))
        XCTAssertThrowsError(try timeline.validate(sourceDuration: 4))
        XCTAssertEqual(saved, timeline)
    }
}
