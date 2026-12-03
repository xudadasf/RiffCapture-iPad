import AVFoundation
import SwiftUI

// Geometry is in timeline coordinates. Frame requests are on the video track's source clock.
struct RecordingFilmstripTile {
    let sourceTicks: Int64
    let cell: CGRect
    let visible: CGRect

    static func visibleTiles(clips: [RecordingClip], origin: Double, span: Double,
                             width: CGFloat, height: CGFloat) -> [Self] {
        guard width > 0, height > 0, span > 0 else { return [] }
        let pointsPerSecond = Double(width) / span
        let cellWidth = max(56, height * 16 / 9)
        let interval = Double(cellWidth) / pointsPerSecond
        var tiles = [Self]()
        for clip in clips where clip.track == .video && clip.start < origin + span && clip.end > origin {
            let from = clip.sourceStart + max(0, origin - clip.start)
            let until = clip.sourceStart + min(clip.duration, origin + span - clip.start)
            var index = Int64(floor(from / interval))
            while Double(index) * interval < until {
                let source = Double(index) * interval
                let first = max(clip.sourceStart, source)
                let last = min(clip.sourceStart + clip.duration, Double(index + 1) * interval)
                let x = CGFloat((clip.start - origin + source - clip.sourceStart) * pointsPerSecond)
                let cell = CGRect(x: x, y: 0, width: cellWidth, height: height)
                let left = max(0, x + CGFloat((first - source) * pointsPerSecond))
                let right = min(width, x + CGFloat((last - source) * pointsPerSecond))
                if right > left {
                    let midpoint = first + (last - first) / 2
                    tiles.append(Self(sourceTicks: Int64((midpoint * 60_000).rounded(.down)),
                                      cell: cell, visible: CGRect(x: left, y: 0, width: right - left, height: height)))
                }
                index += 1
            }
        }
        return tiles
    }
}

struct RecordingTimelineFilmstrip: View {
    let source: URL
    let clips: [RecordingClip]
    let origin: Double
    let span: Double
    let width: CGFloat
    let height: CGFloat
    let samplingEnabled: Bool
    @StateObject private var frames = FilmstripFrames()

    var body: some View {
        let tiles = RecordingFilmstripTile.visibleTiles(clips: clips, origin: origin, span: span,
                                                       width: width, height: height)
        // Keep short cuts visible. Only prioritize wider cells when dozens of cuts share the same screen.
        let samples = tiles.count <= 64 ? tiles : Array(tiles.sorted { $0.visible.width > $1.visible.width }.prefix(64))
        let times = samples.map(\.sourceTicks)
        Canvas { context, _ in
            for tile in tiles {
                context.fill(Path(tile.visible), with: .color(.gray.opacity(0.22)))
                guard let image = frames.images[tile.sourceTicks] else { continue }
                let scale = max(tile.cell.width / CGFloat(image.width), height / CGFloat(image.height))
                let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
                let bounds = CGRect(x: tile.cell.midX - size.width / 2, y: (height - size.height) / 2,
                                    width: size.width, height: size.height)
                var cropped = context
                cropped.clip(to: Path(tile.visible))
                cropped.draw(Image(decorative: image, scale: 1), in: bounds)
            }
        }
        .frame(width: width, height: height)
        .task(id: samplingEnabled ? times : []) {
            guard samplingEnabled else { return }
            await frames.load(times: times, from: source)
        }
    }
}

@MainActor
private final class FilmstripFrames: ObservableObject {
    @Published private(set) var images: [Int64: CGImage] = [:]
    private let cache = NSCache<NSNumber, CGImage>()
    private var sourceTrack: (asset: AVURLAsset, start: CMTime)?

    init() {
        cache.countLimit = 96
        cache.totalCostLimit = 8 * 1_024 * 1_024
    }

    func load(times: [Int64], from url: URL) async {
        guard !Task.isCancelled else { return }
        var available = [Int64: CGImage]()
        for time in times {
            available[time] = images[time] ?? cache.object(forKey: NSNumber(value: time))
        }
        images = available
        let missing = times.filter { available[$0] == nil }
        guard !missing.isEmpty else { return }
        do {
            let asset: AVURLAsset
            let start: CMTime
            if let sourceTrack {
                (asset, start) = sourceTrack
            } else {
                asset = AVURLAsset(url: url)
                guard let track = try await asset.loadTracks(withMediaType: .video).first else { return }
                start = try await track.load(.timeRange).start
                try Task.checkCancellation()
                sourceTrack = (asset, start)
            }
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 192, height: 112)
            generator.requestedTimeToleranceBefore = .zero
            generator.requestedTimeToleranceAfter = .zero
            await withTaskCancellationHandler {
                for time in missing {
                    guard !Task.isCancelled else { return }
                    let position = CMTimeAdd(start, CMTime(value: time, timescale: 60_000))
                    guard let frame = try? await generator.image(at: position).image else { continue }
                    guard !Task.isCancelled else { return }
                    cache.setObject(frame, forKey: NSNumber(value: time), cost: frame.bytesPerRow * frame.height)
                    images[time] = frame
                }
            } onCancel: {
                generator.cancelAllCGImageGeneration()
            }
        } catch {
            // A missing or unreadable source leaves the clip selectable and editable.
        }
    }
}
