import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins

struct ScoreOverlayLayout: Codable, Equatable {
    var centerX = 0.5
    // An unspecified height keeps older edits flush against the bottom of any video.
    var centerY: Double? = nil
    var scale = 1.0
    static let scaleRange = 0.25...3.0

    var isValid: Bool {
        (0...1).contains(centerX) && (centerY.map { (0...1).contains($0) } ?? true) && Self.scaleRange.contains(scale)
    }

    // All positions are measured in the upright video, with the origin at its top left.
    func frame(in video: CGRect, viewport: CGSize, heightScale: CGFloat = 1) -> CGRect {
        guard video.width > 0, video.height > 0, viewport.width > 0, viewport.height > 0 else { return .zero }
        let factor = min(video.width / viewport.width, video.height * 0.20 / viewport.height)
        let size = CGSize(width: viewport.width * factor * scale,
                          height: min(video.height * 0.65, viewport.height * factor * heightScale) * scale)
        // Even a strip wider than twice the video can pan until either end is on screen.
        let travel = max(video.width, size.width - video.width)
        let left = video.midX + (centerX - 0.5) * travel - size.width / 2
        let top: CGFloat
        if let centerY {
            top = video.minY + video.height * CGFloat(centerY) - size.height / 2
        } else {
            top = video.maxY - size.height
        }
        return CGRect(x: left, y: top,
                      width: size.width, height: size.height)
    }

    enum Corner: String, CaseIterable {
        case topLeft, topRight, bottomLeft, bottomRight

        var left: Bool { self == .topLeft || self == .bottomLeft }
        var top: Bool { self == .topLeft || self == .topRight }
    }

    func resized(from corner: Corner, by delta: CGPoint, in video: CGRect,
                 viewport: CGSize, heightScale: CGFloat = 1) -> Self {
        let original = frame(in: video, viewport: viewport, heightScale: heightScale)
        guard !original.isEmpty else { return self }
        let sx: CGFloat = corner.left ? -1 : 1
        let sy: CGFloat = corner.top ? -1 : 1
        // A full-width strip can still grow with a vertical drag.
        let vertical = max(0, abs(delta.y) - abs(delta.x)) * (delta.y < 0 ? -1 : 1)
        let change = sx * delta.x / original.width + sy * vertical / max(44, original.height)
        var layout = self
        layout.scale = min(Self.scaleRange.upperBound, max(Self.scaleRange.lowerBound, scale * (1 + change)))
        guard layout.scale != scale else { return self }
        // Move the center by half the actual size change to keep the opposite corner fixed.
        let halfChange = (layout.scale / scale - 1) / 2
        let center = CGPoint(x: original.midX + sx * original.width * halfChange,
                             y: original.midY + sy * original.height * halfChange)
        return layout.centered(at: center, in: video, viewport: viewport, heightScale: heightScale)
    }

    func centered(at point: CGPoint, in video: CGRect, viewport: CGSize, heightScale: CGFloat = 1) -> Self {
        guard video.width > 0, video.height > 0 else { return self }
        let width = frame(in: video, viewport: viewport, heightScale: heightScale).width
        let travel = max(video.width, width - video.width)
        var layout = self
        layout.centerX = min(1, max(0, 0.5 + (point.x - video.midX) / travel))
        layout.centerY = min(1, max(0, (point.y - video.minY) / video.height))
        return layout
    }
}

/// An immutable engraving and its performed beat sequence, including repeated measures.
final class RecordingScoreOverlay: @unchecked Sendable {
    private struct Manifest: Decodable {
        struct Tile: Decodable {
            let file: String
            let x, width: Double
        }
        struct Segment: Decodable {
            let start, end, fromX, toX: Double
        }
        let version: Int
        let viewportWidth, viewportHeight, contentWidth: Double
        let density: Int?
        let barStarts: [Double]?
        let tiles: [Tile]
        let segments: [Segment]
    }

    static let folder = "ScoreOverlay"
    private let directory: URL
    private let manifest: Manifest
    // All boundary positions are on the written score; repeats revisit these same coordinates.
    private let barEdges: [Double]
    private let visibleBars: Int?
    private let stripHeightScale: Double
    var viewportSize: CGSize { CGSize(width: manifest.viewportWidth, height: manifest.viewportHeight) }
    var originalVisibleBars: Int {
        if let density = manifest.density { return density }
        let initial = barPosition(at: manifest.viewportWidth).rounded()
        return min(RecordingEdit.scoreVisibleBarsRange.upperBound, max(1, Int(initial)))
    }
    // NSCache is thread-safe; separate simultaneous preview and export requests can seek freely.
    private let images = NSCache<NSNumber, CIImage>()

    init(directory: URL, visibleBars: Int? = nil) throws {
        self.directory = directory
        let manifestURL = directory.appendingPathComponent("manifest.json")
        try Self.requireFile(manifestURL)
        manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL))
        guard (1...3).contains(manifest.version), manifest.viewportWidth >= 2, manifest.viewportHeight > 0,
              manifest.contentWidth > 0, !manifest.tiles.isEmpty, !manifest.segments.isEmpty else {
            throw CaptureError.message("录制的谱面尺寸或版本有误。")
        }
        var nextX = 0.0
        for (index, tile) in manifest.tiles.enumerated() {
            guard tile.file == "tile-\(index).png", tile.width > 0, abs(tile.x - nextX) < 0.001 else {
                throw CaptureError.message("录制的谱面图块信息无效。")
            }
            try Self.requireFile(directory.appendingPathComponent(tile.file))
            nextX = tile.x + tile.width
        }
        guard abs(nextX - manifest.contentWidth) < 0.001 else {
            throw CaptureError.message("录制的谱面图块宽度不完整。")
        }
        // In v1 and v2 alphaTab exported exactly one partial tile per written measure.
        let starts: [Double]
        if manifest.version >= 3 {
            guard let values = manifest.barStarts, let density = manifest.density,
                  RecordingEdit.scoreVisibleBarsRange.contains(density) else {
                throw CaptureError.message("录制的谱面缺少小节信息。")
            }
            starts = values
        } else {
            starts = manifest.tiles.map(\.x)
        }
        let edges = starts + [manifest.contentWidth]
        guard starts.first == 0, zip(edges, edges.dropFirst()).allSatisfy({ $0.0 < $0.1 }),
              visibleBars.map(RecordingEdit.scoreVisibleBarsRange.contains) ?? true else {
            throw CaptureError.message("谱面的小节范围无效。")
        }
        barEdges = edges
        self.visibleBars = visibleBars
        stripHeightScale = Self.heightScale(edges: edges, width: manifest.viewportWidth, bars: visibleBars)
        var previousEnd = 0.0
        for segment in manifest.segments {
            guard segment.start >= previousEnd - 0.000001, segment.end > segment.start else {
                throw CaptureError.message("谱面演奏时间不连续或有重叠。")
            }
            previousEnd = segment.end
        }
        images.countLimit = max(6, (visibleBars ?? 4) + 2)
    }

    func heightScale(forVisibleBars bars: Int?) -> CGFloat {
        if bars == visibleBars { return stripHeightScale }
        return Self.heightScale(edges: barEdges, width: manifest.viewportWidth, bars: bars)
    }

    private static func heightScale(edges: [Double], width: Double, bars: Int?) -> Double {
        guard let bars else { return 1 }
        let count = min(max(1, bars), edges.count - 1)
        // Keep the overlay frame steady through uneven measures and repeat jumps.
        let spans = (count..<edges.count).map { edges[$0] - edges[$0 - count] }.sorted()
        let typical = (spans[(spans.count - 1) / 2] + spans[spans.count / 2]) / 2
        return width / typical
    }

    private func barPosition(at x: Double) -> Double {
        var lo = 0, hi = barEdges.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if barEdges[mid] <= x { lo = mid } else { hi = mid }
        }
        return Double(lo) + min(1, max(0, (x - barEdges[lo]) / (barEdges[lo + 1] - barEdges[lo])))
    }

    private func x(atBar position: Double) -> Double {
        let index = min(Int(position), barEdges.count - 2)
        return barEdges[index] + (position - Double(index)) * (barEdges[index + 1] - barEdges[index])
    }

    private func readingWindow(at playX: Double) -> ClosedRange<Double> {
        guard let visibleBars else {
            let width = manifest.viewportWidth
            let left = min(max(0, playX - 0.30 * width), max(0, manifest.contentWidth - width))
            return left...(left + width)
        }
        let total = Double(barEdges.count - 1)
        let count = min(total, Double(visibleBars))
        let first = min(total - count, max(0, barPosition(at: playX) - count * 0.30))
        return x(atBar: first)...x(atBar: first + count)
    }

    static func sourceDirectory(in directory: URL, edit: RecordingEdit, importedDirectory: URL? = nil) -> URL {
        if edit.importedScore != nil {
            return importedDirectory ?? RecordingEdit.outputDirectory(in: directory).appendingPathComponent(folder)
        }
        return directory.appendingPathComponent(folder)
    }

    static func isAvailable(in directory: URL, playback: RecordedPlayback?, edit: RecordingEdit = RecordingEdit()) -> Bool {
        if edit.importedScore == nil {
            guard let start = playback?.scoreStartSeconds, start.isFinite, start >= 0 else { return false }
        }
        return (try? RecordingScoreOverlay(directory: sourceDirectory(in: directory, edit: edit))) != nil
    }

    static func snapshot(source: URL, in directory: URL) throws -> URL {
        let overlay = try RecordingScoreOverlay(directory: source)
        let files = FileManager.default
        let destination = directory.appendingPathComponent(folder, isDirectory: true)
        let staging = directory.appendingPathComponent(".score-\(UUID().uuidString)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staging) }
        for name in ["manifest.json"] + overlay.manifest.tiles.map(\.file) {
            try files.copyItem(at: source.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        try files.moveItem(at: staging, to: destination)
        return destination
    }

    static func videoComposition(for asset: AVAsset, directory: URL,
                                 playback: RecordedPlayback?, edit: RecordingEdit, timeline: RecordingTimeline,
                                 hasVideoGaps: Bool, previewLayout: ScoreOverlayPreviewLayout?,
                                 importedDirectory: URL? = nil) async throws -> AVVideoComposition? {
        let showScore = edit.scoreOverlayEnabled && (edit.scoreOverlayOpacity > 0 || edit.scoreBackgroundOpacity > 0)
        guard showScore || hasVideoGaps else { return nil }
        let overlay: RecordingScoreOverlay?
        let scoreStart = edit.importedScore == nil ? playback?.scoreStartSeconds : 0
        if showScore {
            guard let scoreStart, scoreStart.isFinite, scoreStart >= 0 else {
                throw CaptureError.message("本条录制没有可叠加的跟谱素材。")
            }
            overlay = try RecordingScoreOverlay(directory: sourceDirectory(in: directory, edit: edit, importedDirectory: importedDirectory),
                                                visibleBars: edit.scoreVisibleBars)
        } else {
            overlay = nil
        }
        // The filtering composition supplies upright display frames and the same timeline to AVPlayerItem and export.
        let filtered = try await AVVideoComposition.videoComposition(with: asset, applyingCIFiltersWithHandler: { request in
            do {
                guard let sourceTime = timeline.videoSourceTime(at: request.compositionTime.seconds) else {
                    let black = CIImage(color: .black).cropped(to: request.sourceImage.extent)
                    request.finish(with: black, context: nil)
                    return
                }
                let image = try overlay?.frame(over: request.sourceImage, at: (scoreStart ?? 0) + sourceTime,
                    inkOpacity: edit.scoreOverlayOpacity, backgroundOpacity: edit.scoreBackgroundOpacity,
                    layout: previewLayout?.value ?? edit.scoreOverlayLayout, softenEdges: edit.softensScoreEdges) ?? request.sourceImage
                request.finish(with: image, context: nil)
            } catch {
                request.finish(with: error)
            }
        })
        guard hasVideoGaps else { return filtered }
        guard let clocked = filtered.mutableCopy() as? AVMutableVideoComposition else {
            throw CaptureError.message("无法为时间线空白处生成视频帧。")
        }
        // A stretched placeholder has only one sample timestamp. Request frames to the end
        // of the composition even when the final picture clip ends before the audio.
        clocked.sourceTrackIDForFrameTiming = kCMPersistentTrackID_Invalid
        return clocked
    }

    func frame(over source: CIImage, at seconds: Double, inkOpacity: Double, backgroundOpacity: Double,
               layout: ScoreOverlayLayout = ScoreOverlayLayout(), softenEdges: Bool = false) throws -> CIImage {
        let groupOpacity = max(inkOpacity, backgroundOpacity)
        guard groupOpacity > 0 else { return source }
        let canvas = source.extent
        let width = manifest.viewportWidth
        let target = layout.frame(in: CGRect(origin: .zero, size: canvas.size), viewport: viewportSize, heightScale: stripHeightScale)
        guard target.width > 0, target.height > 0 else { return source }
        let scale = target.width / width
        let height = target.height / scale
        let strip = CGRect(x: 0, y: 0, width: width, height: height)
        let playX = playedPosition(at: seconds)
        let window = readingWindow(at: playX)
        let span = window.upperBound - window.lowerBound
        let zoom = min(width / span, height / manifest.viewportHeight)
        let engraving = CGRect(x: (width - span * zoom) / 2, y: (height - manifest.viewportHeight * zoom) / 2,
                               width: span * zoom, height: manifest.viewportHeight * zoom)
        var ink = CIImage(color: .clear).cropped(to: strip)

        var lo = 0, hi = manifest.tiles.count
        while lo < hi {
            let mid = (lo + hi) / 2
            let tile = manifest.tiles[mid]
            if tile.x + tile.width <= window.lowerBound { lo = mid + 1 } else { hi = mid }
        }
        for index in lo..<manifest.tiles.count {
            let tile = manifest.tiles[index]
            guard tile.x < window.upperBound else { break }
            let image = try tileImage(at: index)
            let transform = CGAffineTransform(translationX: engraving.minX + (tile.x - window.lowerBound) * zoom, y: engraving.minY)
                .scaledBy(x: zoom * tile.width / image.extent.width, y: zoom * manifest.viewportHeight / image.extent.height)
            let tileRect = CGRect(x: engraving.minX + (tile.x - window.lowerBound) * zoom, y: engraving.minY,
                                  width: tile.width * zoom, height: engraving.height)
            ink = composite(image.transformed(by: transform), inside: tileRect.intersection(engraving), over: ink)
        }
        let mark = CIFilter.roundedRectangleGenerator()
        let markWidth = min(3, width)
        let cursorX = engraving.minX + (playX - window.lowerBound) * zoom
        mark.extent = CGRect(x: max(0, min(width - markWidth, cursorX - markWidth / 2)),
                             y: height * 0.04, width: markWidth, height: min(12, max(4, height * 0.12)))
        mark.radius = Float(markWidth / 2)
        mark.color = CIColor(red: 7 / 255.0, green: 109 / 255.0, blue: 186 / 255.0)
        if let cursor = mark.outputImage {
            ink = cursor.cropped(to: strip).composited(over: ink)
        }
        // With equal settings, fade the assembled strip once so antialiased edges retain their original appearance.
        let paper = CIImage(color: CIColor(red: 245 / 255.0, green: 242 / 255.0, blue: 233 / 255.0,
                                          alpha: backgroundOpacity / groupOpacity)).cropped(to: strip)
        let stripImage = applyingOpacity(inkOpacity / groupOpacity, to: ink).composited(over: paper)
        let layer = applyingOpacity(groupOpacity, to: softenEdges ? softeningEnds(of: stripImage, in: strip) : stripImage)
        let transform = CGAffineTransform(translationX: canvas.minX + target.minX, y: canvas.maxY - target.maxY)
            .scaledBy(x: scale, y: scale)
        return composite(layer.transformed(by: transform), inside: strip.applying(transform), over: source)
    }

    private func composite(_ image: CIImage, inside rect: CGRect, over background: CIImage) -> CIImage {
        let visible = rect.intersection(background.extent)
        guard !visible.isEmpty else { return background }
        // The matte explicitly selects the untouched background at every pixel outside the rectangle,
        // including when a resampled texture has opaque staff lines at its very last texel.
        let rectangle = CIFilter.roundedRectangleGenerator()
        rectangle.extent = visible
        rectangle.radius = 0
        rectangle.color = .white
        let matte = rectangle.outputImage!.composited(over: CIImage(color: .black)).cropped(to: background.extent)
        let clipped = image.cropped(to: visible).applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: CIImage(color: .clear), kCIInputMaskImageKey: matte
        ]).cropped(to: background.extent)
        return clipped.composited(over: background).cropped(to: background.extent)
    }

    private func applyingOpacity(_ opacity: Double, to image: CIImage) -> CIImage {
        guard opacity < 1 else { return image }
        return image.applyingFilter("CIColorMatrix", parameters: [
            "inputAVector": CIVector(x: 0, y: 0, z: 0, w: opacity)
        ])
    }

    // Only the outer 5% on each side blends to the blurred engraving. The middle
    // and the performance video underneath retain their original detail.
    private func softeningEnds(of image: CIImage, in strip: CGRect) -> CIImage {
        func gradient(edge: CGFloat, inner: CGFloat) -> CIImage {
            let filter = CIFilter.linearGradient()
            filter.point0 = CGPoint(x: edge, y: 0)
            filter.point1 = CGPoint(x: inner, y: 0)
            filter.color0 = .white
            filter.color1 = .black
            return filter.outputImage!.cropped(to: strip)
        }
        let margin = strip.width * 0.05
        let mask = gradient(edge: strip.minX, inner: strip.minX + margin).applyingFilter("CIMaximumCompositing",
            parameters: [kCIInputBackgroundImageKey: gradient(edge: strip.maxX, inner: strip.maxX - margin)])
        let blurred = image.clampedToExtent().applyingGaussianBlur(sigma: min(3, strip.height * 0.06)).cropped(to: strip)
        return blurred.applyingFilter("CIBlendWithMask", parameters: [
            kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: mask
        ]).cropped(to: strip)
    }

    private func playedPosition(at seconds: Double) -> Double {
        let segments = manifest.segments
        var lo = 0, hi = segments.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if segments[mid].start <= seconds { lo = mid + 1 } else { hi = mid }
        }
        let segment = segments[max(0, lo - 1)]
        // Each segment owns its endpoint; a repeat jumps only when its new beat actually starts.
        let fraction = min(1, max(0, (seconds - segment.start) / (segment.end - segment.start)))
        return segment.fromX + fraction * (segment.toX - segment.fromX)
    }

    private func tileImage(at index: Int) throws -> CIImage {
        let key = NSNumber(value: index)
        if let cached = images.object(forKey: key) { return cached }
        let url = directory.appendingPathComponent(manifest.tiles[index].file)
        guard let image = CIImage(contentsOf: url, options: [.applyOrientationProperty: false]),
              !image.extent.isEmpty else {
            throw CaptureError.message("无法读取录制的谱面图块。")
        }
        let tile = manifest.version == 1 ? image.applyingFilter("CIColorCube", parameters: [
            "inputCubeDimension": 16, "inputCubeData": Self.legacyBarNumberCube
        ]) : image
        images.setObject(tile, forKey: key)
        return tile
    }

    // v1 tiles baked alphaTab's #C80000 bar numbers into transparent PNGs.
    // The narrow red-axis correction preserves neutral lines and lettering.
    private static let legacyBarNumberCube: Data = {
        var values: [Float] = []
        values.reserveCapacity(16 * 16 * 16 * 4)
        for b in 0..<16 {
            for g in 0..<16 {
                for r in 0..<16 {
                    let oldRed = g == 0 && b == 0 && r >= 5
                    values.append(contentsOf: [oldRed ? 0 : Float(r) / 15, Float(g) / 15, Float(b) / 15, 1])
                }
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }()

    private static func requireFile(_ url: URL) throws {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, (values.fileSize ?? 0) > 0 else {
            throw CaptureError.message("录制的跟谱文件不完整。")
        }
    }
}
