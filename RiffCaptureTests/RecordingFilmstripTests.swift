import XCTest
@testable import RiffCapture

final class RecordingFilmstripTests: XCTestCase {
    private let clips = [
        RecordingClip(track: .video, sourceStart: 10.25, start: 1, duration: 1.5),
        RecordingClip(track: .guitar, sourceStart: 0, start: 0, duration: 10),
        RecordingClip(track: .video, sourceStart: 25.75, start: 4, duration: 2)
    ]

    func testTrimmedPicturesUseSourceTimeAndLeaveAudioOnlyGapsEmpty() {
        let tiles = RecordingFilmstripTile.visibleTiles(clips: clips, origin: 0, span: 10,
                                                       width: 640, height: 36)
        XCTAssertEqual(tiles.map(\.visible.minX), [64, 112, 256, 272, 336])
        XCTAssertEqual(tiles.map(\.visible.maxX), [112, 160, 272, 336, 384])
        XCTAssertEqual(tiles.map(\.sourceTicks), ticks([10.625, 11.375, 25.875, 26.5, 27.375]))

        let gap = RecordingFilmstripTile.visibleTiles(clips: clips, origin: 2.5, span: 1.5,
                                                     width: 640, height: 36)
        XCTAssertTrue(gap.isEmpty)
    }

    func testZoomAndPanKeepVisibleCellsOnOriginalVideoClock() {
        let first = RecordingFilmstripTile.visibleTiles(clips: clips, origin: 2, span: 2,
                                                       width: 256, height: 36)
        XCTAssertEqual(first.map(\.visible.minX), [0, 32])
        XCTAssertEqual(first.map(\.visible.maxX), [32, 64])
        XCTAssertEqual(first.map(\.sourceTicks), ticks([11.25, 11.625]))

        let second = RecordingFilmstripTile.visibleTiles(clips: clips, origin: 3.75, span: 2,
                                                        width: 256, height: 36)
        XCTAssertEqual(second.map(\.visible.minX), [32, 64, 128, 192])
        XCTAssertEqual(second.map(\.visible.maxX), [64, 128, 192, 256])
        XCTAssertEqual(second.map(\.sourceTicks), ticks([25.875, 26.25, 26.75, 27.25]))
    }

    private func ticks(_ seconds: [Double]) -> [Int64] {
        seconds.map { Int64($0 * 60_000) }
    }
}
