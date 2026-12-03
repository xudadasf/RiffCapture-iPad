import XCTest
@testable import RiffCapture

final class RecordingLibraryTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    func testCompletedRecordingSurvivesLibraryRecreation() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "USB Interface", isUSBInput: true)
        let take = try makeTake(in: folder)
        try library.save(take)

        let reloaded = RecordingLibrary(rootURL: directory)
        let item = try XCTUnwrap(reloaded.recordings.first)
        XCTAssertEqual(reloaded.recordings.count, 1)
        XCTAssertEqual(item.metadata?.duration, 3.5)
        XCTAssertEqual(item.metadata?.audioOffsetSeconds, 0.012)
        XCTAssertEqual(item.inputName, "USB Interface")
        XCTAssertTrue(item.isUSBInput)
        XCTAssertEqual(item.outputURL?.lastPathComponent, "recording.mp4")
        if case .complete = item.status {} else { XCTFail("Saved recording should be complete") }
    }

    func testRepeatedRecordingsNeverReuseDirectory() throws {
        let library = RecordingLibrary(rootURL: directory)
        let first = try library.createRecordingDirectory(inputName: "Mic", isUSBInput: false)
        let second = try library.createRecordingDirectory(inputName: "Mic", isUSBInput: false)
        XCTAssertNotEqual(first, second)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.appendingPathComponent("pending.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.appendingPathComponent("pending.json").path))
    }

    func testCorruptMetadataDoesNotHideOtherRecordingsOrOriginalFiles() throws {
        let library = RecordingLibrary(rootURL: directory)
        let good = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        try library.save(makeTake(in: good))
        let damaged = try library.createRecordingDirectory(inputName: "Mic test", isUSBInput: false)
        _ = try makeTake(in: damaged)
        try Data("not-json".utf8).write(to: damaged.appendingPathComponent("take.json"))

        let reloaded = RecordingLibrary(rootURL: directory)
        XCTAssertEqual(reloaded.recordings.count, 2)
        XCTAssertNotNil(reloaded.recordings.first { $0.directory == good }?.metadata)
        let damagedItem = try XCTUnwrap(reloaded.recordings.first { $0.directory == damaged })
        XCTAssertNil(damagedItem.metadata)
        XCTAssertNotNil(damagedItem.outputURL)
        XCTAssertNotNil(damagedItem.audioURL)
        if case .reviewNeeded = damagedItem.status {} else { XCTFail("Damaged metadata needs review") }
    }

    func testUnfinishedTakeAndFailureReasonSurviveRestart() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "Mic test", isUSBInput: false)
        try Data([1, 2, 3]).write(to: folder.appendingPathComponent("guitar.caf"))
        library.finishRecording(.failure(NSError(domain: "RecordingTest", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "USB disconnected"])))

        let item = try XCTUnwrap(RecordingLibrary(rootURL: directory).recordings.first)
        if case .unfinished = item.status {} else { XCTFail("Incomplete take must remain visible") }
        XCTAssertEqual(item.warning, "USB disconnected")
        XCTAssertNotNil(item.audioURL)
        XCTAssertNil(item.outputURL)
    }

    func testMissingOutputCannotBeMarkedComplete() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        let take = try makeTake(in: folder)
        try FileManager.default.removeItem(at: take.outputURL)
        XCTAssertThrowsError(try library.save(take))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("take.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: take.audioURL.path))
    }

    func testInterruptedExportRetainsOriginalsWhenPartialMP4Exists() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        _ = try makeTake(in: folder)
        library.finishRecording(.failure(CaptureError.message("Export interrupted")))
        let item = try XCTUnwrap(RecordingLibrary(rootURL: directory).recordings.first)
        XCTAssertNotNil(item.audioURL)
        XCTAssertNotNil(item.videoURL)
        XCTAssertNil(item.metadata)
        XCTAssertEqual(item.warning, "Export interrupted")
        if case .reviewNeeded = item.status {} else { XCTFail("An uncommitted MP4 needs review") }
    }

    func testDeletingRecordingRemovesItsMaterialsAndPreservesOtherTakes() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        library.finishRecording(.success(try makeTake(in: folder)))
        let trimmed = folder.appendingPathComponent(RecordingEntry.trimmedFilename)
        try Data([4, 5, 6]).write(to: trimmed)
        let other = try library.createRecordingDirectory(inputName: "Mic", isUSBInput: false)
        library.finishRecording(.failure(CaptureError.message("Interrupted")))

        let first = try XCTUnwrap(library.recordings.first { $0.directory == folder })
        XCTAssertEqual(first.trimmedURL, trimmed)
        try library.deleteRecording(id: first.id)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
        XCTAssertEqual(RecordingLibrary(rootURL: directory).recordings.map(\.directory), [other])
    }

    func testOldMetadataWithoutPlaybackStillLoadsAndRetainsLegacyTrim() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        try library.save(makeTake(in: folder))
        let metadataURL = folder.appendingPathComponent("take.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: metadataURL)) as? [String: Any])
        json.removeValue(forKey: "playback")
        try JSONSerialization.data(withJSONObject: json).write(to: metadataURL)
        try Data([1]).write(to: folder.appendingPathComponent("trimmed.mp4"))
        try Data([2]).write(to: folder.appendingPathComponent("edited.mp4"))

        let item = try XCTUnwrap(RecordingLibrary(rootURL: directory).recordings.first)
        XCTAssertNotNil(item.metadata)
        XCTAssertNil(item.metadata?.playback)
        XCTAssertTrue(item.hasRemixSources)
        XCTAssertNotNil(item.trimmedURL)
        XCTAssertNotNil(item.editedURL)
    }

    func testPlaybackSnapshotRoundTripsAndMissingBackingDisablesRemix() throws {
        let library = RecordingLibrary(rootURL: directory)
        let folder = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        var take = try makeTake(in: folder)
        take.playback = RecordedPlayback(backingFilename: "backing.caf", backingDisplayName: "伴奏",
            backingSourceStartSeconds: 2, backingOffsetSeconds: -0.02, countInBars: 2,
            bpm: 95, beatsPerBar: 6, beatUnit: 8)
        try Data([1]).write(to: folder.appendingPathComponent("backing.caf"))
        try library.save(take)
        var item = try XCTUnwrap(RecordingLibrary(rootURL: directory).recordings.first)
        XCTAssertEqual(item.metadata?.playback, take.playback)
        XCTAssertTrue(item.hasRemixSources)
        try FileManager.default.removeItem(at: folder.appendingPathComponent("backing.caf"))
        item = try XCTUnwrap(RecordingLibrary(rootURL: directory).recordings.first)
        XCTAssertFalse(item.hasRemixSources)
        XCTAssertNotNil(item.outputURL)
    }

    func testCancelledCountInRemovesOnlyEmptyPendingDirectoryWithoutAlert() throws {
        let library = RecordingLibrary(rootURL: directory)
        let empty = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        library.finishRecording(.failure(CaptureError.cancelled))
        XCTAssertFalse(FileManager.default.fileExists(atPath: empty.path))
        XCTAssertNil(library.errorMessage)

        let captured = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        let audio = captured.appendingPathComponent("guitar.caf")
        try Data([1, 2, 3]).write(to: audio)
        library.finishRecording(.failure(CaptureError.cancelled))
        XCTAssertEqual(try Data(contentsOf: audio), Data([1, 2, 3]))
        XCTAssertNil(library.errorMessage)
        XCTAssertEqual(library.recordings.count, 1)
    }

    private func makeTake(in folder: URL) throws -> CapturedTake {
        for filename in ["video.mov", "guitar.caf", "recording.mp4"] {
            try Data([1, 2, 3]).write(to: folder.appendingPathComponent(filename))
        }
        return CapturedTake(directory: folder, videoURL: folder.appendingPathComponent("video.mov"),
                            audioURL: folder.appendingPathComponent("guitar.caf"),
                            outputURL: folder.appendingPathComponent("recording.mp4"),
                            duration: 3.5, inputName: "USB Interface", isUSBInput: true,
                            audioOffsetSeconds: 0.012, warning: nil)
    }
}
