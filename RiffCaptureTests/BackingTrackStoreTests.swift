import AVFoundation
import XCTest
@testable import RiffCapture

@MainActor
final class BackingTrackStoreTests: XCTestCase {
    func testImportCopiesSourceAndRestoresRelativeSelection() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("song.caf")
        try makeAudio(at: source)
        let original = try Data(contentsOf: source)
        let folder = root.appendingPathComponent("Backing")
        let store = BackingTrackStore(directory: folder)
        try await store.importTrack(from: source)
        let copy = try XCTUnwrap(store.selectedURL)
        XCTAssertNotEqual(copy, source)
        XCTAssertEqual(try Data(contentsOf: copy), original)
        XCTAssertEqual(BackingTrackStore(directory: folder).selected, store.selected)
        try store.removeSelection()
        XCTAssertNil(BackingTrackStore(directory: folder).selected)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testInvalidReplacementDoesNotLoseExistingBacking() async throws {
        let root = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("good.caf")
        try makeAudio(at: source)
        let store = BackingTrackStore(directory: root.appendingPathComponent("Backing"))
        try await store.importTrack(from: source)
        let previous = store.selected
        let invalid = root.appendingPathComponent("broken.mp3")
        try Data("invalid audio".utf8).write(to: invalid)
        do {
            try await store.importTrack(from: invalid)
            XCTFail("Invalid audio must not replace the current selection")
        } catch { }
        XCTAssertEqual(store.selected, previous)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(store.selectedURL).path))
    }

    private func makeDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func makeAudio(at url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800))
        buffer.frameLength = buffer.frameCapacity
        buffer.floatChannelData![0].initialize(repeating: 0.1, count: Int(buffer.frameLength))
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}
