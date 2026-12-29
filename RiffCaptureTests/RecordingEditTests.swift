import AVFoundation
import CoreImage
import ImageIO
import XCTest
@testable import RiffCapture

final class RecordingEditTests: XCTestCase {
    private var directory: URL!
    private let playback = RecordedPlayback(backingFilename: "backing.caf", backingDisplayName: "Test backing",
        backingSourceStartSeconds: 0.2, backingOffsetSeconds: 0.8, countInBars: 1,
        bpm: 120, beatsPerBar: 4, beatUnit: 4)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    func testSelectionNearEndClampsFractionalRoundingAndRejectsEmptyIntersection() throws {
        let rounded = try RecordingEdit(startSeconds: 0.9, endSeconds: 1.0000001).selection(duration: 1)
        XCTAssertEqual(rounded, 0.9...1)
        XCTAssertThrowsError(try RecordingEdit(startSeconds: 1.0000001, endSeconds: 1.0000002).selection(duration: 1))
    }

    func testOlderEditSettingsRetainTrimAndMixWithoutEnablingScoreOverlay() throws {
        let old = Data("""
            {"startSeconds":0.25,"endSeconds":1.5,"guitarGain":0.4,"backingGain":0.2,
             "guitarOffsetSeconds":-0.1,"backingOffsetSeconds":0.03}
            """.utf8)
        let restored = try JSONDecoder().decode(RecordingEdit.self, from: old)
        XCTAssertEqual(restored, RecordingEdit(startSeconds: 0.25, endSeconds: 1.5, guitarGain: 0.4,
            backingGain: 0.2, guitarOffsetSeconds: -0.1, backingOffsetSeconds: 0.03))
        XCTAssertFalse(restored.scoreOverlayEnabled)
        XCTAssertThrowsError(try RecordingEdit(scoreOverlayOpacity: -0.1).selection(duration: 2))
        XCTAssertThrowsError(try RecordingEdit(scoreOverlayOpacity: 1.1).selection(duration: 2))
        XCTAssertThrowsError(try RecordingEdit(scoreBackgroundOpacity: -0.1).selection(duration: 2))
        XCTAssertThrowsError(try RecordingEdit(scoreBackgroundOpacity: 1.1).selection(duration: 2))
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: old) as? [String: Any])
        legacy["scoreOverlayEnabled"] = true
        legacy["scoreOverlayOpacity"] = 0.35
        let legacyOverlay = try JSONDecoder().decode(RecordingEdit.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(legacyOverlay.scoreOverlayOpacity, 0.35)
        XCTAssertEqual(legacyOverlay.scoreBackgroundOpacity, 0.35)
        XCTAssertEqual(legacyOverlay.scoreOverlayLayout, ScoreOverlayLayout())
        XCTAssertNil(legacyOverlay.scoreVisibleBars)
        for invalid in [0, 9] {
            XCTAssertThrowsError(try RecordingEdit(scoreVisibleBars: invalid).selection(duration: 2))
        }
    }

    func testLegacyDensitySelectsWrittenMeasuresInPreviewAndSavedMovie() async throws {
        try await makeMaterials(videoWidth: 320, videoHeight: 180)
        try makeScoreOverlay()
        let folder = directory.appendingPathComponent("ScoreOverlay")
        let old = try RecordingScoreOverlay(directory: folder)
        XCTAssertEqual(old.originalVisibleBars, 1)
        XCTAssertEqual(old.heightScale(forVisibleBars: 8), 0.5, accuracy: 0.001, "Two-bar score should fill the window")
        var scored = playback
        scored.scoreStartSeconds = 0
        var edit = RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 1, scoreBackgroundOpacity: 1)
        let original = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let originalPixel = try await redSample(in: original.asset, seconds: 0.1, x: 240, y: 172,
                                                 videoComposition: original.videoComposition)
        XCTAssertGreaterThan(originalPixel, 225)
        edit.scoreVisibleBars = 8
        let adjusted = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let previewPixel = try await redSample(in: adjusted.asset, seconds: 0.1, x: 240, y: 172,
                                                videoComposition: adjusted.videoComposition)
        XCTAssertLessThan(previewPixel, 25, "Black second measure must appear inside the original horizontal frame")
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let output = RecordingEdit.outputDirectory(in: directory)
        let exported = try await redSample(in: AVURLAsset(url: output.appendingPathComponent("edited.mp4")),
                                           seconds: 0.1, x: 240, y: 172)
        XCTAssertEqual(exported, previewPixel, accuracy: 12)
        let saved = try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: output.appendingPathComponent("edit.json")))
        XCTAssertEqual(saved.scoreVisibleBars, 8)
    }

    func testStaffLinesStopAtTileAndOverlayEdgesInPreviewAndMovie() async throws {
        try await makeMaterials(videoWidth: 320, videoHeight: 180, changesBrightness: true)
        try makeScoreOverlay()
        let folder = directory.appendingPathComponent("ScoreOverlay")
        try writeTile(gray: 0, to: folder.appendingPathComponent("tile-0.png"),
                      ink: [CGRect(x: 0, y: 6, width: 320, height: 20)])
        try writeTile(gray: 0, to: folder.appendingPathComponent("tile-1.png"),
                      ink: [CGRect(x: 0, y: 0, width: 320, height: 4)])
        var scored = playback
        scored.scoreStartSeconds = 0
        let edit = RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 0.93, scoreBackgroundOpacity: 0.27,
            scoreOverlayLayout: ScoreOverlayLayout(centerX: 0.5, centerY: 0.5, scale: 0.75), scoreVisibleBars: 2)
        let raw = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let base = try await redSample(in: raw, seconds: 1.2, x: 16, y: 90)
        let prepared = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        func verify(_ asset: AVAsset, composition: AVVideoComposition? = nil) async throws {
            // This window includes both tiles and occupies x=40...280. The first tile has full-width ink at y=90.
            for x in [16, 304] {
                let outside = try await redSample(in: asset, seconds: 1.2, x: x, y: 90, videoComposition: composition)
                XCTAssertEqual(outside, base, accuracy: 6, "The original video must survive on both sides of the strip")
            }
            let line = try await redSample(in: asset, seconds: 1.2, x: 100, y: 90, videoComposition: composition)
            let paper = try await redSample(in: asset, seconds: 1.2, x: 219, y: 90, videoComposition: composition)
            XCTAssertLessThan(line, base - 55)
            XCTAssertGreaterThan(paper, line + 65, "The first tile's staff cannot extend into the second tile")
        }
        try await verify(prepared.asset, composition: try XCTUnwrap(prepared.videoComposition))
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let movie = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        try await verify(AVURLAsset(url: movie))
    }

    func testDensityCropsUnequalMeasuresInsideTilesAndPreservesGlyphProportions() throws {
        try makeScoreOverlay()
        let folder = directory.appendingPathComponent("ScoreOverlay")
        let url = folder.appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        manifest["version"] = 3
        manifest["density"] = 3
        manifest["barStarts"] = [0, 80, 160, 320]
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        try writeTile(gray: 0, to: folder.appendingPathComponent("tile-0.png"),
                      ink: [CGRect(x: 12, y: 10, width: 8, height: 8), CGRect(x: 110, y: 10, width: 8, height: 8)])
        let source = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 180))
        let context = CIContext()
        func blackGlyphs(bars: Int) throws -> [CGRect] {
            let overlay = try RecordingScoreOverlay(directory: folder, visibleBars: bars)
            let frame = try overlay.frame(over: source, at: 0, inkOpacity: 1, backgroundOpacity: 0)
            var bytes = [UInt8](repeating: 0, count: 320 * 180 * 4)
            bytes.withUnsafeMutableBytes {
                context.render(frame, toBitmap: $0.baseAddress!, rowBytes: 320 * 4, bounds: source.extent,
                               format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            var boxes: [CGRect] = []
            for x in 0..<320 {
                let rows = (0..<180).filter { y in
                    let pixel = (320 * y + x) * 4
                    return bytes[pixel] < 25 && bytes[pixel + 1] < 25 && bytes[pixel + 2] < 25
                }
                guard let top = rows.first, let bottom = rows.last else { continue }
                let column = CGRect(x: x, y: top, width: 1, height: bottom - top + 1)
                if let last = boxes.last, last.maxX == CGFloat(x) {
                    boxes[boxes.count - 1] = last.union(column)
                } else { boxes.append(column) }
            }
            return boxes
        }
        let sparse = try blackGlyphs(bars: 1)
        let dense = try blackGlyphs(bars: 2)
        XCTAssertEqual(sparse.count, 1)
        XCTAssertEqual(dense.count, 2)
        let large = try XCTUnwrap(sparse.first)
        let small = try XCTUnwrap(dense.first)
        XCTAssertGreaterThan(large.width, small.width * 1.6)
        XCTAssertEqual(large.width, large.height, accuracy: 2)
        XCTAssertEqual(small.width, small.height, accuracy: 2)
        manifest["barStarts"] = [0, 80, 80]
        try JSONSerialization.data(withJSONObject: manifest).write(to: url)
        XCTAssertThrowsError(try RecordingScoreOverlay(directory: folder))
    }

    func testLegacyRedNumbersFullHeightCursorAndEdgeBlurInPreviewAndExport() async throws {
        try await makeMaterials(videoWidth: 320, videoHeight: 180)
        try makeScoreOverlay()
        let folder = directory.appendingPathComponent("ScoreOverlay")
        try writeTile(gray: 0, red: 200.0 / 255, to: folder.appendingPathComponent("tile-0.png"))
        let originalTile = try Data(contentsOf: folder.appendingPathComponent("tile-0.png"))
        let overlay = try RecordingScoreOverlay(directory: folder)
        let source = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 320, height: 180))
        let context = CIContext()
        let hard = try overlay.frame(over: source, at: 0.1, inkOpacity: 1, backgroundOpacity: 0)
        let soft = try overlay.frame(over: source, at: 0.1, inkOpacity: 1, backgroundOpacity: 0, softenEdges: true)
        func rgb(_ image: CIImage, _ x: Int, _ y: Int) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            bytes.withUnsafeMutableBytes {
                context.render(image, toBitmap: $0.baseAddress!, rowBytes: 4,
                               bounds: CGRect(x: x, y: y, width: 1, height: 1), format: .RGBA8,
                               colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            return bytes
        }
        XCTAssertLessThan(rgb(hard, 120, 16).prefix(3).max()!, 12, "v1 red bar-number ink becomes black")
        for x in [2, 317] {
            let clear = rgb(hard, x, 7)[0]
            XCTAssertGreaterThan(clear, 245)
            XCTAssertLessThan(Int(rgb(soft, x, 7)[0]), Int(clear) - 8, "Blur must spread ink into adjacent clear pixels")
        }
        for y in 5...26 {
            XCTAssertEqual(rgb(hard, 120, y), rgb(soft, 120, y))
        }
        // Compare the same point on the playhead over black ink and over white paper.
        XCTAssertGreaterThan(Int(rgb(hard, 32, 4)[0]) - Int(rgb(hard, 32, 16)[0]), 100)
        let blueRows = (0..<32).filter { y in
            let p = rgb(hard, 32, y)
            return Int(p[2]) > Int(p[0]) + 30 && p[2] > p[1]
        }
        XCTAssertEqual(blueRows, Array(0..<32), "The playhead must span the entire score strip")
        XCTAssertEqual(rgb(hard, 32, 32), rgb(source, 32, 32), "The playhead must stay inside the strip")

        var scored = playback
        scored.scoreStartSeconds = 0
        let edit = RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 1, scoreBackgroundOpacity: 1,
                                 softensScoreEdges: true)
        let preview = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let effect = try XCTUnwrap(preview.videoComposition)
        let previewEdge = try await redSample(in: preview.asset, seconds: 0.1, x: 3, y: 155, videoComposition: effect)
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let output = RecordingEdit.outputDirectory(in: directory)
        let exportEdge = try await redSample(in: AVURLAsset(url: output.appendingPathComponent("edited.mp4")),
                                             seconds: 0.1, x: 3, y: 155)
        XCTAssertEqual(previewEdge, exportEdge, accuracy: 12)
        let saved = try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: output.appendingPathComponent("edit.json")))
        XCTAssertTrue(saved.softensScoreEdges)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("tile-0.png")), originalTile)
    }

    func testScoreResizeKeepsOppositeCornerAndAspectRatio() {
        let video = CGRect(x: 35, y: 10, width: 320, height: 180)
        let viewport = CGSize(width: 320, height: 32)
        let start = ScoreOverlayLayout(centerX: 0.5, centerY: 0.5, scale: 0.5)
        let before = start.frame(in: video, viewport: viewport, heightScale: 2)
        for corner in ScoreOverlayLayout.Corner.allCases {
            let dx: CGFloat = corner.left ? -80 : 80
            let resized = start.resized(from: corner, by: CGPoint(x: dx, y: 0),
                                        in: video, viewport: viewport, heightScale: 2)
            let after = resized.frame(in: video, viewport: viewport, heightScale: 2)
            XCTAssertEqual(resized.scale, 0.75, accuracy: 0.001)
            XCTAssertEqual(after.width, before.width * 1.5, accuracy: 0.001)
            XCTAssertEqual(after.height, before.height * 1.5, accuracy: 0.001)
            XCTAssertEqual(corner.left ? after.maxX : after.minX, corner.left ? before.maxX : before.minX, accuracy: 0.001)
            XCTAssertEqual(corner.top ? after.maxY : after.minY, corner.top ? before.maxY : before.minY, accuracy: 0.001)
            let dy: CGFloat = corner.top ? -1000 : 1000
            XCTAssertEqual(start.resized(from: corner, by: CGPoint(x: 0, y: dy), in: video, viewport: viewport).scale, 3)
            XCTAssertEqual(start.resized(from: corner, by: CGPoint(x: 0, y: -dy), in: video, viewport: viewport).scale, 0.25)
        }
    }

    func testScoreOverlayGeometryScalesWithUprightVideoAndLetterbox() throws {
        let viewport = CGSize(width: 320, height: 32)
        let landscape = CGRect(x: 35, y: 10, width: 320, height: 180)
        let portrait = CGRect(x: 10, y: 35, width: 180, height: 320)
        XCTAssertEqual(ScoreOverlayLayout().frame(in: landscape, viewport: viewport),
                       CGRect(x: 35, y: 158, width: 320, height: 32))
        XCTAssertEqual(ScoreOverlayLayout().frame(in: portrait, viewport: viewport),
                       CGRect(x: 10, y: 337, width: 180, height: 18))
        let placement = ScoreOverlayLayout(centerX: 0.75, centerY: 0.25, scale: 0.5)
        XCTAssertEqual(placement.frame(in: landscape, viewport: viewport), CGRect(x: 195, y: 47, width: 160, height: 16))
        XCTAssertEqual(placement.frame(in: CGRect(x: 0, y: 0, width: 1920, height: 1080), viewport: viewport),
                       CGRect(x: 960, y: 222, width: 960, height: 96))
        let zoom = ScoreOverlayLayout(scale: 3)
        let right = zoom.centered(at: CGPoint(x: -400, y: landscape.midY), in: landscape, viewport: viewport)
        let left = zoom.centered(at: CGPoint(x: 800, y: landscape.midY), in: landscape, viewport: viewport)
        XCTAssertEqual(right.frame(in: landscape, viewport: viewport).maxX, landscape.maxX)
        XCTAssertEqual(left.frame(in: landscape, viewport: viewport).minX, landscape.minX)
        for invalid in [ScoreOverlayLayout(centerX: .nan), ScoreOverlayLayout(centerY: -0.01), ScoreOverlayLayout(scale: 0)] {
            XCTAssertThrowsError(try RecordingEdit(scoreOverlayLayout: invalid).selection(duration: 2))
        }
    }

    func testMovedAndScaledScorePreviewsAndExportsAtDisplayCoordinates() async throws {
        let landscape = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 320, ty: 0)
        try await makeMaterials(videoWidth: 180, videoHeight: 320, transform: landscape)
        try makeScoreOverlay()
        var scored = playback
        scored.scoreStartSeconds = 0.2
        let small = ScoreOverlayLayout(centerX: 0.75, centerY: 0.25, scale: 0.5)
        let enlarged = ScoreOverlayLayout(centerX: 0, centerY: 0, scale: 2)
        var edit = RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 1, scoreBackgroundOpacity: 1,
                                 scoreOverlayLayout: small)
        let live = ScoreOverlayPreviewLayout(small)
        let preview = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0,
                                                         playback: scored, edit: edit, previewLayout: live)
        let rendered = try XCTUnwrap(preview.playerItem().videoComposition)
        let smallPreview = try await redSample(in: preview.asset, seconds: 0.1, x: 240, y: 45, videoComposition: rendered)
        XCTAssertGreaterThan(smallPreview, 225)
        live.value = enlarged
        let largePreview = try await redSample(in: preview.asset, seconds: 0.1, x: 248, y: 8, videoComposition: rendered)
        XCTAssertGreaterThan(largePreview, 225)

        let base = try await redSample(in: AVURLAsset(url: directory.appendingPathComponent("video.mov")), seconds: 0.1)
        let url = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let first = AVURLAsset(url: url)
        let smallExport = try await redSample(in: first, seconds: 0.1, x: 240, y: 45)
        let leftOfStrip = try await redSample(in: first, seconds: 0.1, x: 130, y: 45)
        let formerBottom = try await redSample(in: first, seconds: 0.1, x: 240, y: 162)
        XCTAssertEqual(smallExport, smallPreview, accuracy: 8)
        XCTAssertEqual(leftOfStrip, base, accuracy: 8)
        XCTAssertEqual(formerBottom, base, accuracy: 8)
        edit.scoreOverlayLayout = enlarged
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: scored, edit: edit)
        let second = AVURLAsset(url: url)
        let largeExport = try await redSample(in: second, seconds: 0.1, x: 248, y: 8)
        let belowStrip = try await redSample(in: second, seconds: 0.1, x: 248, y: 45)
        XCTAssertEqual(largeExport, largePreview, accuracy: 8)
        XCTAssertEqual(belowStrip, base, accuracy: 8)
        let saved = try JSONDecoder().decode(RecordingEdit.self,
            from: Data(contentsOf: url.deletingLastPathComponent().appendingPathComponent("edit.json")))
        XCTAssertEqual(saved.scoreOverlayLayout, enlarged)
    }

    func testAddReplaceAndRestoreScoreOnPreviouslyUnscoredMP4() async throws {
        try await makeMaterials(videoWidth: 320, videoHeight: 180)
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0)
        let raw = directory.appendingPathComponent("recording.mp4")
        let original = try Data(contentsOf: raw)
        try makeScoreOverlay()
        let recorded = directory.appendingPathComponent("ScoreOverlay")
        let chosen = directory.appendingPathComponent("selected-score")
        try FileManager.default.moveItem(at: recorded, to: chosen)
        var edit = RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 1, scoreBackgroundOpacity: 1)
        edit.importedScore = EditScoreReference(id: UUID(), filename: "新谱.gp")
        let preview = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: nil,
            playback: nil, edit: edit, importedDirectory: chosen)
        let previewOverlay = try XCTUnwrap(preview.playerItem().videoComposition)
        let previewRed = try await redSample(in: preview.asset, seconds: 0.1, videoComposition: previewOverlay)
        XCTAssertGreaterThan(previewRed, 225)
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: nil, playback: nil, edit: edit,
                                        importedDirectory: chosen)
        let output = RecordingEdit.outputDirectory(in: directory)
        let mp4 = output.appendingPathComponent("edited.mp4")
        let settings = output.appendingPathComponent("edit.json")
        let restored = try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: settings))
        XCTAssertEqual(restored, edit)
        XCTAssertTrue(RecordingScoreOverlay.isAvailable(in: directory, playback: nil, edit: restored))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorded.path))
        let exported = try await redSample(in: AVURLAsset(url: mp4), seconds: 0.1)
        XCTAssertEqual(exported, previewRed, accuracy: 8)

        // A subsequent save restores artwork from Edit/ without the original Files-provider URL.
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: nil, playback: nil, edit: restored)
        let beforeFailure = try Data(contentsOf: mp4)
        do {
            try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: nil, playback: nil, edit: edit,
                                            importedDirectory: directory.appendingPathComponent("missing-score"))
            XCTFail("An invalid replacement must preserve the previous publication")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: mp4), beforeFailure)
        XCTAssertEqual(try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: settings)), restored)
        try writeTile(gray: 0, to: chosen.appendingPathComponent("tile-0.png"))
        edit.importedScore = EditScoreReference(id: UUID(), filename: "另一份.gp")
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: nil, playback: nil, edit: edit,
                                        importedDirectory: chosen)
        let replacement = try await redSample(in: AVURLAsset(url: mp4), seconds: 0.1)
        XCTAssertLessThan(replacement, 30)
        try makeScoreOverlay()
        var takeWithScore = playback
        takeWithScore.scoreStartSeconds = 0.2
        let originalTile = try Data(contentsOf: recorded.appendingPathComponent("tile-0.png"))
        edit.importedScore = nil
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: nil, playback: takeWithScore, edit: edit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("ScoreOverlay").path))
        XCTAssertEqual(try Data(contentsOf: recorded.appendingPathComponent("tile-0.png")), originalTile)
        XCTAssertEqual(try Data(contentsOf: raw), original)
    }

    func testScoreOverlayPixelsFollowRecordingAndTrimWithAdjustableOpacity() async throws {
        let landscape = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: 320, ty: 0)
        try await makeMaterials(videoWidth: 180, videoHeight: 320, transform: landscape)
        var scored = playback
        scored.scoreStartSeconds = 0.2
        XCTAssertFalse(RecordingScoreOverlay.isAvailable(in: directory, playback: scored))
        try makeScoreOverlay()
        XCTAssertTrue(RecordingScoreOverlay.isAvailable(in: directory, playback: scored))
        XCTAssertFalse(RecordingScoreOverlay.isAvailable(in: directory, playback: playback))

        let originalURL = directory.appendingPathComponent("recording.mp4")
        let rawURL = directory.appendingPathComponent("video.mov")
        let rawBytes = try Data(contentsOf: rawURL)
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0, playback: scored)
        let original = try Data(contentsOf: originalURL)
        let clean = AVURLAsset(url: originalURL)
        let base = try await redSample(in: clean, seconds: 0.1)
        let rawRed = try await redSample(in: AVURLAsset(url: rawURL), seconds: 0.1)
        XCTAssertEqual(base, rawRed, accuracy: 8)
        let editedURL = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        func save(_ edit: RecordingEdit, audioOffset: Double? = 0) async throws -> AVURLAsset {
            try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: audioOffset,
                                            playback: scored, edit: edit)
            return AVURLAsset(url: editedURL)
        }

        let off = try await save(RecordingEdit())
        let offRed = try await redSample(in: off, seconds: 0.1)
        XCTAssertEqual(offRed, base, accuracy: 8)
        let zero = try await save(RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 0, scoreBackgroundOpacity: 0))
        let zeroRed = try await redSample(in: zero, seconds: 0.1)
        XCTAssertEqual(zeroRed, base, accuracy: 8)
        let half = try await save(RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 0.5, scoreBackgroundOpacity: 0.5))
        let halfRed = try await redSample(in: half, seconds: 0.1)
        let opaque = try await save(RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 1, scoreBackgroundOpacity: 1))
        let white = try await redSample(in: opaque, seconds: 0.1)
        let black = try await redSample(in: opaque, seconds: 0.8)
        let outside = try await redSample(in: opaque, seconds: 0.1, y: 24)
        XCTAssertGreaterThan(white, 225)
        XCTAssertLessThan(black, 30)
        XCTAssertGreaterThan(halfRed, base + (white - base) * 0.32)
        XCTAssertLessThan(halfRed, base + (white - base) * 0.78)
        XCTAssertEqual(outside, base, accuracy: 8)

        let inkOnly = try await save(RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 1, scoreBackgroundOpacity: 0))
        let visibleInk = try await redSample(in: inkOnly, seconds: 0.8)
        let clearPaper = try await redSample(in: inkOnly, seconds: 0.8, y: 152)
        XCTAssertEqual(visibleInk, black, accuracy: 8)
        XCTAssertEqual(clearPaper, base, accuracy: 8)
        let paperOnly = try await save(RecordingEdit(scoreOverlayEnabled: true, scoreOverlayOpacity: 0, scoreBackgroundOpacity: 1))
        let hiddenInk = try await redSample(in: paperOnly, seconds: 0.8)
        let visiblePaper = try await redSample(in: paperOnly, seconds: 0.8, y: 152)
        XCTAssertGreaterThan(visiblePaper, 225)
        XCTAssertEqual(hiddenInk, visiblePaper, accuracy: 8)

        // Output 0.2s corresponds to source video 0.8s and score 1.0s.
        // The original mixed MP4 can also be used as the picture source when raw audio is unavailable.
        let trim = RecordingEdit(startSeconds: 0.6, endSeconds: 1.5, scoreOverlayEnabled: true, scoreOverlayOpacity: 1)
        let preview = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: nil,
                                                          playback: scored, edit: trim)
        let composition = try XCTUnwrap(preview.playerItem().videoComposition)
        let previewRed = try await redSample(in: preview.asset, seconds: 0.2, videoComposition: composition)
        let trimmed = try await save(trim, audioOffset: nil)
        let trimmedRed = try await redSample(in: trimmed, seconds: 0.2)
        XCTAssertEqual(previewRed, black, accuracy: 10)
        XCTAssertEqual(trimmedRed, previewRed, accuracy: 10)
        let saved = try JSONDecoder().decode(RecordingEdit.self,
            from: Data(contentsOf: editedURL.deletingLastPathComponent().appendingPathComponent("edit.json")))
        XCTAssertEqual(saved, trim)
        XCTAssertEqual(try Data(contentsOf: originalURL), original)
        XCTAssertEqual(try Data(contentsOf: rawURL), rawBytes)
    }

    func testRawTimelineExportWithReorderedVideoSplitAudioAndBlackGaps() async throws {
        try await verifyTimelineExport(useRaw: true)
    }

    func testMixedMP4TimelineExportWithReorderedVideoSplitAudioAndBlackGaps() async throws {
        try await verifyTimelineExport(useRaw: false)
    }

    private func verifyTimelineExport(useRaw: Bool) async throws {
        try await makeMaterials(videoWidth: 320, videoHeight: 180, changesBrightness: true)
        try makeScoreOverlay()
        var scored = playback
        scored.scoreStartSeconds = 0.2
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0, playback: scored)
        var timeline = RecordingTimeline.initial(selection: 0.2...1.6, hasAudio: true, hasBacking: useRaw)
        let first = try XCTUnwrap(timeline.clips.first { $0.track == .video })
        try timeline.split(first.id, at: 0.4, linked: false)
        let middle = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 0.4 })
        try timeline.split(middle.id, at: 0.8, linked: false)
        let last = try XCTUnwrap(timeline.clips.first { $0.track == .video && $0.start == 0.8 })
        try timeline.remove(middle.id, linked: false)
        try timeline.move(first.id, to: 1.8, linked: false)
        try timeline.move(last.id, to: 0.3, linked: false)
        try timeline.move(first.id, to: 1.2, linked: false)

        let audio = try XCTUnwrap(timeline.clips.first { $0.track == .guitar })
        try timeline.split(audio.id, at: 0.2, linked: false)
        let tail = try XCTUnwrap(timeline.clips.first { $0.track == .guitar && $0.start == 0.2 })
        try timeline.move(tail.id, to: 1.7, linked: false)
        let edit = RecordingEdit(guitarGain: 1, backingGain: 1, scoreOverlayEnabled: true,
                                 scoreOverlayOpacity: 1, scoreBackgroundOpacity: 1, timeline: timeline)
        let offset: Double? = useRaw ? 0 : nil
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: offset, playback: scored, edit: edit)
        let url = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        let attachment = XCTAttachment(data: try Data(contentsOf: url), uniformTypeIdentifier: "public.mpeg-4")
        attachment.name = useRaw ? "raw-timeline.mp4" : "mixed-timeline.mp4"
        attachment.lifetime = .deleteOnSuccess
        add(attachment)
        let movie = AVURLAsset(url: url)
        let duration = try await movie.load(.duration).seconds
        XCTAssertEqual(duration, 2.9, accuracy: 0.04)

        // Later source picture and score are now first. The retained earlier clip follows the cut.
        let frames = try await decodedVideoFrames(in: movie)
        func displayed(in frames: [TestedVideoFrame], at seconds: Double) throws -> TestedVideoFrame {
            let time = CMTime(seconds: seconds, preferredTimescale: 60_000)
            let frame = frames.first { CMTimeRangeContainsTime($0.range, time: time) }
            return try XCTUnwrap(frame, "No decoded picture at \(seconds)s. Video frame ranges: \(frames.map { [$0.range.start.seconds, $0.range.end.seconds] })")
        }
        let original = AVURLAsset(url: directory.appendingPathComponent("recording.mp4"))
        let originalFrames = try await decodedVideoFrames(in: original)
        let dark = try displayed(in: originalFrames, at: 0.3).picture
        let light = try displayed(in: originalFrames, at: 1.2).picture
        XCTAssertGreaterThan(light, dark + 60)
        let firstFrame = try displayed(in: frames, at: 0.5)
        let lastFrame = try displayed(in: frames, at: 1.3)
        XCTAssertEqual(firstFrame.picture, light, accuracy: 10)
        XCTAssertEqual(lastFrame.picture, dark, accuracy: 10)
        XCTAssertLessThan(firstFrame.score, 30)
        XCTAssertGreaterThan(lastFrame.score, 225)
        for second in [0.1, 1.0, 1.8, 2.899] {
            let frame = try displayed(in: frames, at: second)
            XCTAssertLessThan(frame.picture, 15, "Picture gap at \(second)s")
            XCTAssertLessThan(frame.score, 15, "Score must disappear in picture gaps")
        }

        let samples = try await decode(url)
        XCTAssertGreaterThan(rms(samples, in: 0.05...0.15), 0.15)
        XCTAssertGreaterThan(rms(samples, in: 1.73...1.77), 0.15)
        XCTAssertLessThan(rms(samples, in: 0.55...0.75), 0.01)
        // The separate backing keeps its location. A baked-in backing moves with the MP4 audio.
        let middleBacking = rms(samples, in: 0.97...1.07)
        let lateBacking = rms(samples, in: 2.46...2.56)
        XCTAssertGreaterThan(useRaw ? middleBacking : lateBacking, 0.14)
        XCTAssertLessThan(useRaw ? lateBacking : middleBacking, 0.01)
    }

    func testReplacingEditedPairPublishesMatchingSettingsAndVideo() async throws {
        try await makeMaterials()
        let edit = RecordingEdit(startSeconds: 0.1, endSeconds: 1.1)
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: RecordingEdit())
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: edit)
        let pair = RecordingEdit.outputDirectory(in: directory)
        let restored = try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: pair.appendingPathComponent("edit.json")))
        XCTAssertEqual(restored, edit)
        let duration = try await AVURLAsset(url: pair.appendingPathComponent("edited.mp4")).load(.duration).seconds
        XCTAssertEqual(duration, 1, accuracy: 0.04)
    }

    @MainActor
    func testReplacingThenRemovingImportedBackingPreservesRecordedAudioForRemix() async throws {
        try await makeMaterials()
        try makeAudio(name: "replacement.caf", frequency: 220, sounding: 1.6...1.8)
        let first = directory.appendingPathComponent("backing.caf")
        let originalBytes = try Data(contentsOf: first)
        let store = BackingTrackStore(directory: directory.appendingPathComponent("Selected"))
        try await store.importTrack(from: first)

        let libraryRoot = directory.appendingPathComponent("Recordings", isDirectory: true)
        let library = RecordingLibrary(rootURL: libraryRoot)
        let take = try library.createRecordingDirectory(inputName: "USB", isUSBInput: true)
        for name in ["video.mov", "guitar.caf"] {
            try FileManager.default.moveItem(at: directory.appendingPathComponent(name), to: take.appendingPathComponent(name))
        }
        let copy = try BackingTrackStore.snapshot(source: XCTUnwrap(store.selectedURL), in: take)
        XCTAssertEqual(copy.lastPathComponent, playback.backingFilename)
        let duration = try await TakeExporter.export(directory: take, audioOffsetSeconds: 0, playback: playback)
        library.finishRecording(.success(CapturedTake(directory: take, videoURL: take.appendingPathComponent("video.mov"),
            audioURL: take.appendingPathComponent("guitar.caf"), outputURL: take.appendingPathComponent("recording.mp4"),
            duration: duration, inputName: "USB", isUSBInput: true, audioOffsetSeconds: 0, warning: nil, playback: playback)))

        try library.resolveReview(id: XCTUnwrap(library.pendingReview?.id), save: true)
        try await store.importTrack(from: directory.appendingPathComponent("replacement.caf"))
        let newSelection = try XCTUnwrap(store.selectedURL)
        XCTAssertNotEqual(try Data(contentsOf: newSelection), originalBytes)
        XCTAssertThrowsError(try BackingTrackStore.snapshot(source: newSelection, in: take))
        try store.removeSelection()
        XCTAssertEqual(try Data(contentsOf: copy), originalBytes)

        let item = try XCTUnwrap(RecordingLibrary(rootURL: libraryRoot).recordings.first)
        let metadata = try XCTUnwrap(item.metadata)
        try await TakeExporter.saveEdit(directory: item.directory, audioOffsetSeconds: metadata.audioOffsetSeconds,
            playback: metadata.playback, edit: RecordingEdit(guitarGain: 0, backingGain: 1))
        let edited = try XCTUnwrap(RecordingLibrary(rootURL: libraryRoot).recordings.first?.editedURL)
        let samples = try await decode(edited)
        XCTAssertGreaterThan(rms(samples, in: 1.2...1.3), 0.2, "Only the originally selected track has a tone here")
        XCTAssertLessThan(rms(samples, in: 1.45...1.55), 0.01)
    }

    func testAudioOnlyMixKeepsThreeSourcesIndependentDuringPreviewAndExport() async throws {
        try makeAudio(name: "guitar.caf", frequency: 440, sounding: 0.1...0.3)
        try makeAudio(name: "backing.caf", frequency: 880, sounding: 0.5...0.8)
        try makeAudio(name: "metronome.caf", frequency: 1_600, sounding: 0.65...0.85)
        var sources = playback
        sources.metronomeFilename = "metronome.caf"
        sources.metronomeOffsetSeconds = -0.1
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0, playback: sources, mode: .audioOnly)
        let original = directory.appendingPathComponent("recording.m4a")
        let originalBytes = try Data(contentsOf: original)
        let samples = try await decode(original)
        XCTAssertGreaterThan(rms(samples, in: 0.16...0.24), 0.17)
        XCTAssertLessThan(rms(samples, in: 0.60...0.70), 0.008, "The initial export omits the monitor click")

        let edit = RecordingEdit(guitarGain: 0, backingGain: 0, metronomeGain: 0.5)
        let preview = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0,
            playback: sources, edit: edit, mode: .audioOnly)
        XCTAssertEqual(Set(preview.audioTracks.keys), [.guitar, .backing, .metronome])
        let videoTracks = try await preview.asset.loadTracks(withMediaType: .video)
        XCTAssertTrue(videoTracks.isEmpty)
        let item = preview.playerItem()
        for step in 0...100 {
            var volume = edit
            volume.metronomeGain = Double(step) / 100
            XCTAssertFalse(volume.requiresNewComposition(comparedWith: edit))
            item.audioMix = preview.audioMix(for: volume)
            XCTAssertTrue(item.asset === preview.asset)
        }
        var shifted = edit
        shifted.metronomeOffsetSeconds = 0.2
        XCTAssertTrue(shifted.requiresNewComposition(comparedWith: edit))
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0,
            playback: sources, edit: edit, mode: .audioOnly)
        let output = RecordingEdit.outputDirectory(in: directory)
        let edited = try await decode(output.appendingPathComponent("edited.m4a"))
        XCTAssertLessThan(rms(edited, in: 0.16...0.24), 0.008)
        XCTAssertLessThan(rms(edited, in: 1.16...1.24), 0.008)
        XCTAssertEqual(rms(edited, in: 0.60...0.70), 0.4 * 0.5 / sqrt(2), accuracy: 0.015)
        XCTAssertEqual(try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: output.appendingPathComponent("edit.json"))), edit)
        XCTAssertEqual(try Data(contentsOf: original), originalBytes)
        let baked = try await RecordingComposer.rendered(source: original, edit: RecordingEdit(), mode: .audioOnly)
        XCTAssertEqual(Set(baked.audioTracks.keys), [.guitar], "A rendered M4A is one baked mix")
    }

    func testDefaultExportMixesOnlyRawInputAndBackingWithIndependentGains() async throws {
        try await makeMaterials(videoWidth: 320, videoHeight: 180)
        try makeAudio(name: "metronome.caf", frequency: 1_600, sounding: 0...1.8)
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0, playback: playback)
        let samples = try await decode(directory.appendingPathComponent("recording.mp4"))
        XCTAssertEqual(rms(samples, in: 0.3...0.4), 0.4 * 0.8 / sqrt(2), accuracy: 0.025)
        XCTAssertEqual(rms(samples, in: 1.2...1.3), 0.4 * 0.65 / sqrt(2), accuracy: 0.025)
        XCTAssertLessThan(rms(samples, in: 0.7...0.8), 0.008, "Unreferenced click audio must not enter the export")
        let source = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let exported = AVURLAsset(url: directory.appendingPathComponent("recording.mp4"))
        let sourcePixel = try await redSample(in: source, seconds: 0.8)
        let exportedPixel = try await redSample(in: exported, seconds: 0.8)
        XCTAssertEqual(exportedPixel, sourcePixel, accuracy: 8, "A take without a score keeps the original picture")
    }

    func testEditOffsetsAndTrimUseSameCompositionAndPreserveAllOriginals() async throws {
        try await makeMaterials()
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0, playback: playback)
        try Data([3, 2, 1]).write(to: directory.appendingPathComponent("trimmed.mp4"))
        let names = ["video.mov", "guitar.caf", "backing.caf", "recording.mp4", "trimmed.mp4"]
        let before = try names.map { try Data(contentsOf: directory.appendingPathComponent($0)) }
        let edit = RecordingEdit(startSeconds: 0.1, endSeconds: 1.5, guitarGain: 0.25,
                                 backingGain: 0.5, guitarOffsetSeconds: 0.1, backingOffsetSeconds: -0.1)
        let preview = try await TakeExporter.composition(directory: directory, audioOffsetSeconds: 0,
                                                         playback: playback, edit: edit)
        XCTAssertEqual(preview.duration, 1.4, accuracy: 0.001)
        XCTAssertEqual(preview.audioMix?.inputParameters.count, 2)
        XCTAssertNotNil(preview.playerItem().audioMix)
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: edit)
        let output = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        let exportedDuration = try await AVURLAsset(url: output).load(.duration).seconds
        XCTAssertEqual(exportedDuration, preview.duration, accuracy: 0.04)
        let samples = try await decode(output)
        XCTAssertEqual(rms(samples, in: 0.3...0.4), 0.4 * 0.25 / sqrt(2), accuracy: 0.02)
        XCTAssertEqual(rms(samples, in: 1.0...1.1), 0.4 * 0.5 / sqrt(2), accuracy: 0.02)
        XCTAssertLessThan(rms(samples, in: 0.6...0.75), 0.008)
        let saved = try JSONDecoder().decode(RecordingEdit.self,
            from: Data(contentsOf: RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edit.json")))
        XCTAssertEqual(saved, edit)
        for (name, original) in zip(names, before) {
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(name)), original, name)
        }
    }

    func testInvalidOrCancelledEditLeavesPreviousExportAndSettingsUntouched() async throws {
        try await makeMaterials()
        let originalEdit = RecordingEdit(startSeconds: 0.1, endSeconds: 1.5)
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: originalEdit)
        let output = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        let settings = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edit.json")
        let originalOutput = try Data(contentsOf: output)
        let originalSettings = try Data(contentsOf: settings)
        for edit in [RecordingEdit(endSeconds: 4), RecordingEdit(guitarGain: 1.1),
                     RecordingEdit(backingOffsetSeconds: .nan), RecordingEdit(startSeconds: 1, endSeconds: 0.5)] {
            do {
                try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: edit)
                XCTFail("Invalid edit should fail")
            } catch { }
        }
        let folder = try XCTUnwrap(directory)
        let backing = playback
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await TakeExporter.saveEdit(directory: folder, audioOffsetSeconds: 0, playback: backing,
                                            edit: RecordingEdit(endSeconds: 1))
        }
        do { try await cancelled.value; XCTFail("Cancelled export should fail") }
        catch is CancellationError { }
        XCTAssertEqual(try Data(contentsOf: output), originalOutput)
        XCTAssertEqual(try Data(contentsOf: settings), originalSettings)
    }

    func testMissingRawAudioCanStillTrimOriginalMP4WithoutGuessingAlignment() async throws {
        try await makeMaterials()
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0, playback: playback)
        let original = try Data(contentsOf: directory.appendingPathComponent("recording.mp4"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("guitar.caf"))
        let edit = RecordingEdit(startSeconds: 0.1, endSeconds: 1.5, guitarGain: 0, backingGain: 0)
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: nil, playback: playback, edit: edit)
        let samples = try await decode(RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4"))
        XCTAssertGreaterThan(rms(samples, in: 0.2...0.3), 0.15, "Fallback trims the existing mix; it must not pretend to mute unavailable individual tracks")
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("recording.mp4")), original)
    }

    func testUnsafeBackingPathsAndInvalidSourceStartsAreRejected() async throws {
        try await makeMaterials()
        for filename in ["../backing.caf", "sub/backing.caf", "sub\\backing.caf", ""] {
            let unsafe = RecordedPlayback(backingFilename: filename, backingDisplayName: nil,
                backingSourceStartSeconds: 0, backingOffsetSeconds: 0, countInBars: 0,
                bpm: 120, beatsPerBar: 4, beatUnit: 4)
            XCTAssertThrowsError(try unsafe.backingURL(in: directory))
        }
        let outside = RecordedPlayback(backingFilename: "backing.caf", backingDisplayName: nil,
            backingSourceStartSeconds: 9, backingOffsetSeconds: 0, countInBars: 0,
            bpm: 120, beatsPerBar: 4, beatUnit: 4)
        do {
            _ = try await RecordingComposer.raw(directory: directory, audioOffsetSeconds: 0, playback: outside, edit: RecordingEdit())
            XCTFail("A source start after the end cannot produce a valid backing track")
        } catch { }
    }

    func testMetadataWriteFailureDoesNotReplacePreviousEditedVideo() async throws {
        try await makeMaterials()
        try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: RecordingEdit())
        let output = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edited.mp4")
        let original = try Data(contentsOf: output)
        let metadata = RecordingEdit.outputDirectory(in: directory).appendingPathComponent("edit.json")
        try FileManager.default.removeItem(at: metadata)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
        do {
            try await TakeExporter.saveEdit(directory: directory, audioOffsetSeconds: 0, playback: playback, edit: RecordingEdit(endSeconds: 1))
            XCTFail("Invalid metadata destination must prevent commit")
        } catch { }
        XCTAssertEqual(try Data(contentsOf: output), original)
    }

    private func makeScoreOverlay() throws {
        let overlay = directory.appendingPathComponent("ScoreOverlay", isDirectory: true)
        try FileManager.default.createDirectory(at: overlay, withIntermediateDirectories: false)
        let manifest = """
            {"version":1,"viewportWidth":320,"viewportHeight":32,"contentWidth":640,
             "tiles":[{"file":"tile-0.png","x":0,"width":320},{"file":"tile-1.png","x":320,"width":320}],
             "segments":[{"start":0,"end":2,"fromX":0,"toX":640}]}
            """
        try Data(manifest.utf8).write(to: overlay.appendingPathComponent("manifest.json"))
        try writeTile(gray: 1, to: overlay.appendingPathComponent("tile-0.png"))
        try writeTile(gray: 0, to: overlay.appendingPathComponent("tile-1.png"))
    }

    private func writeTile(gray: CGFloat, red: CGFloat? = nil, to url: URL,
                           ink: [CGRect] = [CGRect(x: 0, y: 8, width: 320, height: 16)]) throws {
        let context = try XCTUnwrap(CGContext(data: nil, width: 320, height: 32, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(red: red ?? gray, green: gray, blue: gray, alpha: 1)
        for rect in ink { context.fill(rect) }
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
    }

    private struct TestedVideoFrame {
        var range: CMTimeRange
        let picture: Double
        let score: Double
    }

    private func decodedVideoFrames(in asset: AVAsset) async throws -> [TestedVideoFrame] {
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let track = try XCTUnwrap(tracks.first)
        let trackRange = try await track.load(.timeRange)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptureError.message("Test video reader failed") }
        var frames: [TestedVideoFrame] = []
        while let sample = output.copyNextSampleBuffer() {
            let buffer = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            guard CVPixelBufferGetWidth(buffer) == 320, CVPixelBufferGetHeight(buffer) == 180,
                  CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
                throw CaptureError.message("Test video is not the expected 320 × 180 landscape frame")
            }
            defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
            let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
            let stride = CVPixelBufferGetBytesPerRow(buffer)
            func red(at y: Int) -> Double {
                var sum = 0
                for row in (y - 2)...(y + 2) {
                    for x in 126...130 { sum += Int(bytes[row * stride + x * 4 + 2]) }
                }
                return Double(sum) / 25
            }
            let range = CMTimeRange(start: CMSampleBufferGetPresentationTimeStamp(sample),
                                    duration: CMSampleBufferGetDuration(sample))
            frames.append(TestedVideoFrame(range: range, picture: red(at: 24), score: red(at: 162)))
        }
        XCTAssertEqual(reader.status, .completed)
        frames.sort { $0.range.start < $1.range.start }
        for index in frames.indices {
            let range = frames[index].range
            let next = index + 1 < frames.count ? frames[index + 1].range.start : trackRange.end
            // When a decoder omits duration, presentation runs to the next video timestamp or video track end.
            // An explicit shorter duration describes a real hole; the audio or container duration cannot fill it.
            let end = range.duration.isNumeric && range.duration > .zero ? CMTimeMinimum(range.end, next) : next
            frames[index].range = CMTimeRange(start: range.start, end: end)
        }
        return frames
    }

    private func redSample(in asset: AVAsset, seconds: Double, x: Int = 128, y: Int = 162,
                           videoComposition: AVVideoComposition? = nil, line: UInt = #line) async throws -> Double {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.videoComposition = videoComposition
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let frame: CGImage
        do { frame = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image }
        catch { throw CaptureError.message("Could not decode frame at \(seconds)s for line \(line): \(error)") }
        XCTAssertEqual(frame.width, 320)
        XCTAssertEqual(frame.height, 180)
        let crop = try XCTUnwrap(frame.cropping(to: CGRect(x: x - 2, y: y - 2, width: 5, height: 5)))
        let pixel = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        pixel.draw(crop, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Double(try XCTUnwrap(pixel.data).assumingMemoryBound(to: UInt8.self)[0])
    }

    private func makeMaterials(videoWidth: Int = 64, videoHeight: Int = 48,
                               transform: CGAffineTransform = .identity, changesBrightness: Bool = false) async throws {
        try makeAudio(name: "guitar.caf", frequency: 440, sounding: 0.2...0.5)
        try makeAudio(name: "backing.caf", frequency: 880, sounding: 0.5...0.8)
        let writer = try AVAssetWriter(outputURL: directory.appendingPathComponent("video.mov"), fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: videoWidth, AVVideoHeightKey: videoHeight
        ])
        input.transform = transform
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: videoWidth, kCVPixelBufferHeightKey as String: videoHeight
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<54 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData && writer.status == .writing && Date() < deadline {
                try await Task.sleep(for: .milliseconds(1))
            }
            guard input.isReadyForMoreMediaData else { throw CaptureError.message("Test video writer stalled") }
            var pixel: CVPixelBuffer?
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), changesBrightness && frame >= 27 ? 176 : 64, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        writer.endSession(atSourceTime: CMTime(value: 54, timescale: 30))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    private func makeAudio(name: String, frequency: Double, sounding: ClosedRange<Double>) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let file = try AVAudioFile(forWriting: directory.appendingPathComponent(name), settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 96_000))
        buffer.frameLength = buffer.frameCapacity
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for frame in 0..<Int(buffer.frameLength) {
            let time = Double(frame) / format.sampleRate
            channel[frame] = sounding.contains(time) ? Float(0.4 * sin(2 * .pi * frequency * time)) : 0
        }
        try file.write(from: buffer)
    }

    private func decode(_ url: URL) async throws -> [(time: Double, value: Float)] {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        let reader = try AVAssetReader(asset: asset)
        let track = try XCTUnwrap(tracks.first)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptureError.message("Test audio reader failed") }
        var decoded: [(time: Double, value: Float)] = []
        while let sample = output.copyNextSampleBuffer() {
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description))
            let format = try XCTUnwrap(AVAudioFormat(streamDescription: stream))
            let count = CMSampleBufferGetNumSamples(sample)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = buffer.frameCapacity
            XCTAssertEqual(CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count),
                into: buffer.mutableAudioBufferList), noErr)
            let channel = try XCTUnwrap(buffer.floatChannelData)[0]
            let start = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            for frame in 0..<count {
                decoded.append((start + Double(frame) / format.sampleRate, channel[frame * Int(format.channelCount)]))
            }
        }
        XCTAssertEqual(reader.status, .completed)
        return decoded
    }

    private func rms(_ samples: [(time: Double, value: Float)], in range: ClosedRange<Double>) -> Double {
        let selected = samples.filter { range.contains($0.time) }
        guard !selected.isEmpty else { return 0 }
        return sqrt(selected.reduce(0) { $0 + Double($1.value) * Double($1.value) } / Double(selected.count))
    }
}
