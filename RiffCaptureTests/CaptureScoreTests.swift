import AVFoundation
import CoreImage
import SwiftUI
import UIKit
import WebKit
import XCTest
@testable import RiffCapture

final class CaptureScoreTests: XCTestCase {
    func testLastScoreSurvivesSourceRemovalAndCanBeReplacedAndCleared() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("Support/last.plist")
        let store = LastCaptureScore(file: file)
        XCTAssertNil(try store.load())
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "stacked-marks", withExtension: "gp", subdirectory: "Fixtures"))
        let source = directory.appendingPathComponent("练习.gp")
        try FileManager.default.copyItem(at: fixture, to: source)
        let imported = try await CaptureScore.read(from: source)
        try store.save(imported)
        try FileManager.default.removeItem(at: source)

        let reopened = LastCaptureScore(file: file)
        let restored = try XCTUnwrap(reopened.load())
        XCTAssertEqual(restored.filename, "练习.gp")
        XCTAssertEqual(restored.data, imported.data)
        XCTAssertNotEqual(restored.id, imported.id)
        try reopened.save(CaptureScore(filename: "第二首.gp", data: imported.data))
        XCTAssertEqual(try store.load()?.filename, "第二首.gp")
        try reopened.clear()
        XCTAssertNil(try store.load())
    }

    @MainActor
    func testEditingGPPreparesPerformedTilesWithoutSynthesizingAudio() async throws {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "stacked-marks", withExtension: "gp", subdirectory: "Fixtures"))
        let score = try await CaptureScore.read(from: url)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = try XCTUnwrap(scene.windows.first(where: { $0.isKeyWindow })?.rootViewController)
        var state = CaptureScoreState.loading
        var stems: PreparedCaptureScore?
        var artwork: PreparedEditScore?
        let host = UIHostingController(rootView: CaptureScoreView(score: score, barsPerLine: 1, playbackSeconds: 0,
            isPlaying: false, state: Binding(get: { state }, set: { state = $0 }),
            prepared: Binding(get: { stems }, set: { stems = $0 }), onEditScore: { artwork = $0 }))
        controller.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: 771, height: 232)
        controller.view.addSubview(host.view)
        host.didMove(toParent: controller)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }
        try await waitUntil {
            if case .failed(let message) = state { throw CaptureError.message(message) }
            return artwork != nil
        }
        let result = try XCTUnwrap(artwork)
        XCTAssertEqual(result.id, score.id)
        XCTAssertEqual(result.filename, url.lastPathComponent)
        XCTAssertNil(stems)
        let web = try XCTUnwrap(findWebView(in: host.view))
        try await assertMarksAndTiles(in: web, directory: result.directory)
        try assertOverlayRepeatsAndMoves(from: result.directory)
        try assertOverlayRepeatsAndMoves(from: result.directory, visibleBars: 2)
    }

    @MainActor
    func testPreparedStemsAndSingleLineFollowNativeClockAcrossRepeatsAndTempoChange() async throws {
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "clock-and-rests", withExtension: "gp", subdirectory: "Fixtures"
        ))
        let score = try CaptureScore(filename: fixture.lastPathComponent, data: Data(contentsOf: fixture))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = try XCTUnwrap(scene.windows.first(where: { $0.isKeyWindow })?.rootViewController)
        var state = CaptureScoreState.loading
        let binding = Binding(get: { state }, set: { state = $0 })
        var prepared: PreparedCaptureScore?
        let audio = Binding(get: { prepared }, set: { prepared = $0 })
        func scoreView(bars: Int, seconds: Double = 0, playing: Bool = false) -> CaptureScoreView {
            CaptureScoreView(score: score, barsPerLine: bars, playbackSeconds: seconds,
                             isPlaying: playing, state: binding, prepared: audio)
        }
        let host = UIHostingController(rootView: scoreView(bars: 4))
        controller.addChild(host)
        host.view.frame = CGRect(x: 0, y: 0, width: 771, height: 232)
        controller.view.addSubview(host.view)
        host.didMove(toParent: controller)
        defer {
            host.willMove(toParent: nil)
            host.view.removeFromSuperview()
            host.removeFromParent()
        }

        try await waitUntil {
            if case .failed(let message) = state { throw CaptureError.message(message) }
            return state == .ready
        }
        let stems = try XCTUnwrap(prepared)
        XCTAssertEqual(stems.duration, 18, accuracy: 0.01)
        XCTAssertEqual(stems.bpm, 120)
        XCTAssertEqual(stems.beatsPerBar, 4)
        XCTAssertEqual(stems.beatUnit, 4)
        XCTAssertEqual(stems.countInBoundaries, [0, 0.5, 1, 1.5, 2])
        let notes = try AVAudioFile(forReading: stems.scoreAudioURL)
        let clicks = try AVAudioFile(forReading: stems.clickURL)
        XCTAssertEqual(notes.length, clicks.length)
        XCTAssertEqual(notes.processingFormat.sampleRate, 48_000)
        XCTAssertGreaterThan(try peak(in: notes, at: 0), 0.01)
        XCTAssertLessThan(try peak(in: notes, at: 9), 0.001)
        XCTAssertGreaterThan(try peak(in: clicks, at: 9), 0.01)
        let webView = try XCTUnwrap(findWebView(in: host.view))
        try await waitUntil { try await self.javascriptFlag("document.querySelector('#score svg text') != null", in: webView) }
        let opening = try await geometry(forBar: 0, in: webView)
        try await assertLiveScoreStyle(in: webView)
        let fourBarAssets = stems.overlayDirectory
        try assertTileInk(from: fourBarAssets, in: CGRect(x: opening.thirdFretX - 4, y: opening.fretTop,
                                                           width: 8, height: opening.fretHeight))
        XCTAssertTrue(opening.singleRowFits)
        XCTAssertGreaterThan(opening.lineWidth, opening.viewportWidth * 0.85)
        XCTAssertGreaterThan(opening.fretHeight, 16)
        XCTAssertGreaterThanOrEqual(opening.fretTop, 0)
        XCTAssertLessThanOrEqual(opening.fretTop + opening.fretHeight, host.view.bounds.height)
        let image: UIImage = try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: nil) { image, error in
                if let image { continuation.resume(returning: image) }
                else { continuation.resume(throwing: error ?? CaptureError.message("Missing score snapshot")) }
            }
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "Guitar Pro – four bars on iPad mini"
        attachment.lifetime = .keepAlways
        add(attachment)

        host.rootView = scoreView(bars: 8)
        try await waitUntil {
            guard let sample = try? await self.geometry(forBar: 0, in: webView) else { return false }
            return sample.visibleBars > opening.visibleBars && state == .ready
                && prepared?.overlayDirectory != nil && prepared?.overlayDirectory != fourBarAssets
        }
        let eightBarAssets = try XCTUnwrap(prepared?.overlayDirectory)
        host.rootView = scoreView(bars: 1)
        try await waitUntil {
            guard let sample = try? await self.geometry(forBar: 0, in: webView) else { return false }
            return sample.visibleBars == 1 && state == .ready
                && prepared?.overlayDirectory != nil && prepared?.overlayDirectory != eightBarAssets
        }
        let oneBarAssets = try XCTUnwrap(prepared?.overlayDirectory)
        try assertOverlayRepeatsAndMoves(from: oneBarAssets)

        func position(_ seconds: Double, bar: Int) async throws -> ScoreGeometry {
            host.rootView = scoreView(bars: 1, seconds: seconds, playing: true)
            try await waitUntil {
                try await self.javascriptFlag("Math.abs(api.timePosition - \(seconds * 1000)) < 1", in: webView)
            }
            // Let the brief cursor and sheet transitions reach the native sample.
            try await Task.sleep(for: .milliseconds(80))
            return try await self.geometry(forBar: bar, in: webView)
        }
        let note = try await position(1, bar: 0)
        let singleCursor = try await javascriptFlag("document.querySelectorAll('.at-cursor-bar, .at-cursor-beat, .at-highlight').length === 0", in: webView)
        XCTAssertTrue(singleCursor, "Only the app's playhead should overlay the playing score")
        XCTAssertEqual(note.cursorX, note.thirdFretX, accuracy: 5)
        let firstPass = try await position(2.2, bar: 1)
        // This four-beat rest must scroll even when the active beat has not changed.
        let early = try await position(3.12, bar: 1)
        let late = try await position(3.38, bar: 1)
        XCTAssertLessThan(late.barLeft, early.barLeft - 1)
        XCTAssertGreaterThan(late.cursorX - late.barLeft, early.cursorX - early.barLeft + 1)
        assertPlayhead(in: late)
        let before = try await position(3.98, bar: 1)
        let after = try await position(4.02, bar: 2)
        XCTAssertLessThanOrEqual(after.scoreLeft, before.scoreLeft + 1)
        XCTAssertLessThan(abs(after.scoreLeft - before.scoreLeft), before.barWidth * 0.15)
        assertPlayhead(in: after)

        // At 8s the score repeats from bar 4 to bar 2. At 16s it switches to 180 BPM and 3/4.
        let repeatEnd = try await position(7.9, bar: 3)
        let secondPass = try await position(8.2, bar: 1)
        XCTAssertGreaterThan(secondPass.scoreLeft, repeatEnd.scoreLeft + 4)
        XCTAssertEqual(firstPass.barLeft, secondPass.barLeft, accuracy: 2)
        assertPlayhead(in: secondPass)
        let changedMeter = try await position(16.2, bar: 5)
        assertPlayhead(in: changedMeter)
        let last = try await position(17.2, bar: 6)
        assertPlayhead(in: last)
        try await Task.sleep(for: .milliseconds(200))
        let clockIsNative = try await javascriptFlag("Math.abs(api.timePosition - 17200) < 1", in: webView)
        XCTAssertTrue(clockIsNative)

        // Recording can outlast its score. Keep the final bar visible until the actual stop.
        host.rootView = scoreView(bars: 1, seconds: 20, playing: true)
        try await waitUntil { try await self.javascriptFlag("Math.abs(api.timePosition - 18000) < 30", in: webView) }
        let end = try await geometry(forBar: 6, in: webView)
        assertPlayhead(in: end)
        XCTAssertGreaterThan(end.cursorX - end.barLeft, last.cursorX - last.barLeft + 1)
        host.rootView = scoreView(bars: 1, seconds: 21, playing: true)
        try await Task.sleep(for: .milliseconds(200))
        let stillAtEnd = try await geometry(forBar: 6, in: webView)
        XCTAssertEqual(stillAtEnd.barLeft, end.barLeft, accuracy: 1)
        XCTAssertEqual(stillAtEnd.cursorX, end.cursorX, accuracy: 1)

        host.rootView = scoreView(bars: 4, seconds: 21, playing: false)
        try await waitUntil { try await self.javascriptFlag("api.timePosition === 0", in: webView) }
        let stopped = try await geometry(forBar: 0, in: webView)
        XCTAssertEqual(stopped.scoreLeft, opening.scoreLeft, accuracy: 1)
        try await Task.sleep(for: .milliseconds(200))
        let held = try await geometry(forBar: 0, in: webView)
        XCTAssertEqual(held.scoreLeft, stopped.scoreLeft, accuracy: 1)
        let clockStopped = try await javascriptFlag("api.timePosition === 0", in: webView)
        XCTAssertTrue(clockStopped)
        // A selected GP must not become recordable with usable audio but missing art.
        _ = try await javascriptFlag("window.exportScoreOverlay = async () => { throw Error('tile write failed'); }; true", in: webView)
        host.rootView = scoreView(bars: 2)
        try await waitUntil {
            if case .failed(let reason) = state { return reason.contains("tile write failed") && prepared == nil }
            return false
        }
    }

    @MainActor
    private func assertLiveScoreStyle(in view: WKWebView) async throws {
        struct Style: Decodable {
            struct Number: Decodable { let label: String; let rgba: [Int] }
            let numbers: [Number]
            let cursorRGBA: [Int]
            let viewportHeight, cursorWidth, cursorHeight, bottomInset: Double
        }
        let value = try await view.evaluateJavaScript("""
            (() => {
                const numbers = [...document.querySelectorAll('#score .at-surface-svg > text')]
                    .filter(t => /^\\d+\\s+$/.test(t.textContent));
                const color = document.createElement('canvas').getContext('2d');
                const cursor = document.getElementById('playhead').getBoundingClientRect();
                const viewport = document.getElementById('viewport').getBoundingClientRect();
                color.fillStyle = getComputedStyle(document.getElementById('playhead')).backgroundColor;
                color.fillRect(0, 0, 1, 1);
                return JSON.stringify({
                    cursorRGBA: Array.from(color.getImageData(0, 0, 1, 1).data),
                    numbers: numbers.map(t => {
                        color.clearRect(0, 0, 1, 1);
                        color.fillStyle = getComputedStyle(t).fill;
                        color.fillRect(0, 0, 1, 1);
                        return {label: t.textContent.trim(), rgba: Array.from(color.getImageData(0, 0, 1, 1).data)};
                    }),
                    viewportHeight: viewport.height, cursorWidth: cursor.width, cursorHeight: cursor.height,
                    bottomInset: viewport.bottom - cursor.bottom
                });
            })()
            """)
        let json = try XCTUnwrap(value as? String)
        let style = try JSONDecoder().decode(Style.self, from: Data(json.utf8))
        let measurement = XCTAttachment(string: json)
        measurement.name = "Live score style measurements"
        measurement.lifetime = .keepAlways
        add(measurement)
        XCTAssertEqual(style.numbers.map(\.label), (1...7).map { String($0) })
        for number in style.numbers {
            XCTAssertEqual(number.rgba, [0, 0, 0, 255], "Color of bar \(number.label)")
        }
        XCTAssertGreaterThan(style.viewportHeight, 0)
        XCTAssertEqual(style.cursorRGBA.count, 4)
        for (actual, expected) in zip(style.cursorRGBA, [64, 172, 255, 115]) {
            XCTAssertEqual(Double(actual), Double(expected), accuracy: 3)
        }
        XCTAssertEqual(style.cursorWidth, 3, accuracy: 0.1)
        XCTAssertEqual(style.cursorHeight, style.viewportHeight, accuracy: 0.1)
        XCTAssertEqual(style.bottomInset, 0, accuracy: 0.1)
    }

    @MainActor
    private func assertMarksAndTiles(in view: WKWebView, directory: URL) async throws {
        // This test GP has a printed score plus tablature, with simultaneous text on the first beat.
        let script = """
            (() => {
                const text = [...document.querySelectorAll('#score svg text')];
                const labels = ['[A] Verse', 'Am7', 'P.M.', 'let the note ring', 'LetRing', 'H'];
                if (!['\\uE050', '\\uE06D'].every(clef => text.some(node => node.textContent === clef))) return '[]';
                return JSON.stringify(labels.map(label => {
                    const r = text.find(node => node.textContent.trim() === label).getBoundingClientRect();
                    return [r.x, r.y, r.width, r.height];
                }));
            })()
            """
        let result = try await view.evaluateJavaScript(script)
        let json = try XCTUnwrap(result as? String)
        let boxes = try JSONDecoder().decode([[Double]].self, from: Data(json.utf8))
        XCTAssertEqual(boxes.count, 6, "The GP's standard notation, tablature and printed marks must all be present")
        let rectangles = boxes.map { CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]) }
        for (index, rect) in rectangles.prefix(3).enumerated() {
            for other in rectangles.prefix(index) {
                XCTAssertFalse(rect.intersects(other), "Labels starting on the same beat must be readable independently")
            }
        }
        for rect in rectangles {
            try assertTileInk(from: directory, in: rect)
        }
    }

    private func assertTileInk(from directory: URL, in rect: CGRect) throws {
        struct TileLayout: Decodable {
            struct Tile: Decodable { let file: String; let width: Double }
            let viewportHeight: Double
            let tiles: [Tile]
        }
        let layout = try JSONDecoder().decode(TileLayout.self, from: Data(contentsOf: directory.appendingPathComponent("manifest.json")))
        let tile = try XCTUnwrap(layout.tiles.first)
        let image = try XCTUnwrap(UIImage(contentsOfFile: directory.appendingPathComponent(tile.file).path)?.cgImage)
        // Sample the position measured in the live WKWebView in the separately rendered editing/export PNG.
        let sx = Double(image.width) / tile.width
        let sy = Double(image.height) / layout.viewportHeight
        let glyph = try XCTUnwrap(image.cropping(to: rect.applying(CGAffineTransform(scaleX: sx, y: sy)).integral))
        let context = try XCTUnwrap(CGContext(data: nil, width: 12, height: 16, bitsPerComponent: 8, bytesPerRow: 48,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(glyph, in: CGRect(x: 0, y: 0, width: 12, height: 16))
        let rgba = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        let inkRows = (0..<16).filter { y in
            (0..<12).contains { x in
                let i = 4 * (12 * y + x)
                return rgba[i + 3] > 40 && rgba[i] < 130
            }
        }
        XCTAssertGreaterThan(inkRows.count, 3, "The same mark should be engraved in the export tile at \(rect)")
        XCTAssertTrue((0..<192).contains { rgba[4 * $0 + 3] < 20 }, "The engraving should retain transparent space")
    }

    private func assertOverlayRepeatsAndMoves(from directory: URL, visibleBars: Int? = nil) throws {
        let take = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: take, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: take) }
        let captured = try RecordingScoreOverlay.snapshot(source: directory, in: take)
        XCTAssertThrowsError(try RecordingScoreOverlay.snapshot(source: directory, in: take))
        let overlay = try RecordingScoreOverlay(directory: captured, visibleBars: visibleBars)
        if visibleBars != nil {
            struct Measures: Decodable {
                let version, density: Int
                let barStarts: [Double]
            }
            let map = try JSONDecoder().decode(Measures.self, from: Data(contentsOf: captured.appendingPathComponent("manifest.json")))
            XCTAssertEqual(map.version, 3)
            XCTAssertEqual(map.density, 1)
            XCTAssertEqual(map.barStarts.count, 7, "Repeated playback returns to the same seven printed measures")
            XCTAssertEqual(overlay.originalVisibleBars, map.density)
            XCTAssertGreaterThan(overlay.heightScale(forVisibleBars: 1), overlay.heightScale(forVisibleBars: 2))
        }
        let context = CIContext()
        let source = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25))
            .cropped(to: CGRect(x: 0, y: 0, width: 771, height: 700))
        func frame(at seconds: Double, inkOpacity: Double = 1, backgroundOpacity: Double = 1) throws -> [UInt8] {
            let frame = try overlay.frame(over: source, at: seconds, inkOpacity: inkOpacity, backgroundOpacity: backgroundOpacity)
            var bytes = [UInt8](repeating: 0, count: 771 * 140 * 4)
            bytes.withUnsafeMutableBytes { buffer in
                context.render(frame, toBitmap: buffer.baseAddress!, rowBytes: 771 * 4,
                    bounds: CGRect(x: 0, y: 0, width: 771, height: 140), format: .RGBA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB())
            }
            return stride(from: 0, to: bytes.count, by: 4).map { bytes[$0] }
        }
        func changedPixels(_ first: [UInt8], _ second: [UInt8]) -> Int {
            zip(first, second).reduce(into: 0) { count, pair in
                if abs(Int(pair.0) - Int(pair.1)) > 40 { count += 1 }
            }
        }
        let firstPass = try frame(at: 2.2)
        let sourcePixels = try frame(at: 2.2, inkOpacity: 0, backgroundOpacity: 0)
        let inkOnly = try frame(at: 2.2, backgroundOpacity: 0)
        let engravedPixels = changedPixels(inkOnly, sourcePixels)
        XCTAssertGreaterThan(engravedPixels, 500, "Notes and staff lines survive a fully transparent background")
        XCTAssertLessThan(engravedPixels, sourcePixels.count / 2, "Blank space between notes shows the video")
        let laterInBar = try frame(at: 3.38)
        let secondPass = try frame(at: 8.2)
        let finalBar = try frame(at: 17.2)
        let movingPixels = changedPixels(firstPass, laterInBar)
        XCTAssertGreaterThan(movingPixels, 100)
        XCTAssertLessThan(changedPixels(firstPass, secondPass), max(30, movingPixels / 3))
        XCTAssertGreaterThan(changedPixels(secondPass, finalBar), 100)
    }

    private func peak(in file: AVAudioFile, at seconds: Double) throws -> Float {
        file.framePosition = AVAudioFramePosition(seconds * file.processingFormat.sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 12_000))
        try file.read(into: buffer)
        let channel = try XCTUnwrap(buffer.floatChannelData?.pointee)
        return (0..<Int(buffer.frameLength)).reduce(Float(0)) { max($0, abs(channel[$1])) }
    }

    private struct ScoreGeometry: Decodable {
        let scoreLeft, barLeft, barWidth, cursorX, lineWidth, viewportWidth: Double
        let fretHeight, fretTop, thirdFretX, lineTop: Double
        let visibleBars: Int
        let singleRowFits: Bool
    }

    @MainActor
    private func geometry(forBar index: Int, in view: WKWebView) async throws -> ScoreGeometry {
        let script = """
            (() => {
                const score = document.getElementById('score');
                const clip = document.getElementById('line').getBoundingClientRect();
                const box = score.getBoundingClientRect();
                const scoreLeft = box.left;
                const scale = new DOMMatrix(getComputedStyle(score).transform).a;
                const lookup = api.renderer.boundsLookup;
                const bars = api.score.masterBars.map(b => lookup.findMasterBarByIndex(b.index).realBounds);
                const bar = bars[\(index)];
                const singleRowFits = bars.every(b => Math.abs(b.y - bars[0].y) < 1
                    && box.top + b.y * scale >= -1 && box.top + (b.y + b.h) * scale <= window.innerHeight + 1);
                const cursor = document.getElementById('playhead').getBoundingClientRect();
                const third = [...score.querySelectorAll('svg text')].find(e => e.textContent === '3').getBoundingClientRect();
                const visibleBars = bars.filter(b => scoreLeft + b.x * scale >= clip.left - 2
                    && scoreLeft + (b.x + b.w) * scale <= clip.right + 2).length;
                return JSON.stringify({scoreLeft, barLeft: scoreLeft + bar.x * scale, barWidth: bar.w * scale,
                    cursorX: cursor.left + cursor.width / 2, lineWidth: clip.width, lineTop: clip.top, viewportWidth: window.innerWidth, visibleBars, singleRowFits,
                    fretHeight: third.height, fretTop: third.top, thirdFretX: third.left + third.width / 2});
            })()
            """
        let json: String = try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script) { result, error in
                if let json = result as? String { continuation.resume(returning: json) }
                else { continuation.resume(throwing: error ?? CaptureError.message("Missing score geometry")) }
            }
        }
        return try JSONDecoder().decode(ScoreGeometry.self, from: Data(json.utf8))
    }

    private func assertPlayhead(in sample: ScoreGeometry, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(sample.cursorX, max(0, sample.barLeft) - 2, file: file, line: line)
        XCTAssertLessThanOrEqual(sample.cursorX, min(sample.viewportWidth, sample.barLeft + sample.barWidth) + 2,
                                 file: file, line: line)
    }

    @MainActor
    private func findWebView(in view: UIView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for subview in view.subviews {
            if let webView = findWebView(in: subview) { return webView }
        }
        return nil
    }

    @MainActor
    private func javascriptFlag(_ script: String, in view: WKWebView) async throws -> Bool {
        try await withCheckedThrowingContinuation { continuation in
            view.evaluateJavaScript(script) { result, error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: result as? Bool == true)
                }
            }
        }
    }

    @MainActor
    private func waitUntil(_ condition: @MainActor () async throws -> Bool) async throws {
        for _ in 0..<300 {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw CaptureError.message("Timed out waiting for Guitar Pro playback")
    }
}
