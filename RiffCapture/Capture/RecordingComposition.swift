import AVFoundation
import Foundation

struct EditScoreReference: Codable, Equatable {
    let id: UUID
    let filename: String
}

struct RecordingEdit: Codable, Equatable {
    var startSeconds = 0.0
    var endSeconds: Double? = nil
    var guitarGain = 0.8
    var backingGain = 0.65
    var metronomeGain = 0.0
    var guitarOffsetSeconds = 0.0
    var backingOffsetSeconds = 0.0
    var metronomeOffsetSeconds = 0.0
    var scoreOverlayEnabled = false
    var scoreOverlayOpacity = 0.8
    var scoreBackgroundOpacity = 0.8
    var softensScoreEdges = false
    var scoreOverlayLayout = ScoreOverlayLayout()
    var scoreVisibleBars: Int? = nil
    var timeline: RecordingTimeline? = nil
    var linkedEditing = true
    var importedScore: EditScoreReference? = nil

    static let offsetRange = -2.0...2.0
    static let scoreVisibleBarsRange = 1...8

    static func initial(playback: RecordedPlayback?) -> Self {
        // Before accompaniment was recorded, the original MP4 used unity input gain.
        RecordingEdit(guitarGain: playback == nil ? 1 : 0.8)
    }

    static func outputDirectory(in directory: URL) -> URL {
        directory.appendingPathComponent("Edit", isDirectory: true)
    }

    func requiresNewComposition(comparedWith prior: Self) -> Bool {
        var copy = prior
        copy.guitarGain = guitarGain
        copy.backingGain = backingGain
        copy.metronomeGain = metronomeGain
        copy.linkedEditing = linkedEditing
        copy.scoreOverlayLayout = scoreOverlayLayout
        return self != copy
    }

    func selection(duration: Double) throws -> ClosedRange<Double> {
        let end = endSeconds ?? duration
        guard duration.isFinite, duration > 0,
              startSeconds.isFinite, end.isFinite, startSeconds >= 0,
              end <= duration + 0.000001, startSeconds < min(end, duration),
              guitarGain.isFinite, (0...1).contains(guitarGain),
              backingGain.isFinite, (0...1).contains(backingGain),
              metronomeGain.isFinite, (0...1).contains(metronomeGain),
              metronomeOffsetSeconds.isFinite, Self.offsetRange.contains(metronomeOffsetSeconds),
              scoreOverlayOpacity.isFinite, (0...1).contains(scoreOverlayOpacity),
              scoreBackgroundOpacity.isFinite, (0...1).contains(scoreBackgroundOpacity),
              scoreOverlayLayout.isValid,
              scoreVisibleBars.map(Self.scoreVisibleBarsRange.contains) ?? true,
              guitarOffsetSeconds.isFinite, Self.offsetRange.contains(guitarOffsetSeconds),
              backingOffsetSeconds.isFinite, Self.offsetRange.contains(backingOffsetSeconds) else {
            throw CaptureError.message("编辑参数无效，请检查裁剪范围、音量、音轨微调和谱面设置。")
        }
        return startSeconds...min(end, duration)
    }
}

extension RecordingEdit {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init()
        startSeconds = try fields.decode(Double.self, forKey: .startSeconds)
        endSeconds = try fields.decodeIfPresent(Double.self, forKey: .endSeconds)
        guitarGain = try fields.decode(Double.self, forKey: .guitarGain)
        backingGain = try fields.decode(Double.self, forKey: .backingGain)
        metronomeGain = try fields.decodeIfPresent(Double.self, forKey: .metronomeGain) ?? 0
        metronomeOffsetSeconds = try fields.decodeIfPresent(Double.self, forKey: .metronomeOffsetSeconds) ?? 0
        guitarOffsetSeconds = try fields.decode(Double.self, forKey: .guitarOffsetSeconds)
        backingOffsetSeconds = try fields.decode(Double.self, forKey: .backingOffsetSeconds)
        scoreOverlayEnabled = try fields.decodeIfPresent(Bool.self, forKey: .scoreOverlayEnabled) ?? scoreOverlayEnabled
        scoreOverlayOpacity = try fields.decodeIfPresent(Double.self, forKey: .scoreOverlayOpacity) ?? scoreOverlayOpacity
        scoreBackgroundOpacity = try fields.decodeIfPresent(Double.self, forKey: .scoreBackgroundOpacity) ?? scoreOverlayOpacity
        softensScoreEdges = try fields.decodeIfPresent(Bool.self, forKey: .softensScoreEdges) ?? false
        scoreOverlayLayout = try fields.decodeIfPresent(ScoreOverlayLayout.self, forKey: .scoreOverlayLayout) ?? scoreOverlayLayout
        scoreVisibleBars = try fields.decodeIfPresent(Int.self, forKey: .scoreVisibleBars)
        timeline = try fields.decodeIfPresent(RecordingTimeline.self, forKey: .timeline)
        // Older multitrack edits did not remember the mode. Reopen them safely in independent mode.
        linkedEditing = try fields.decodeIfPresent(Bool.self, forKey: .linkedEditing) ?? (timeline == nil)
        importedScore = try fields.decodeIfPresent(EditScoreReference.self, forKey: .importedScore)
    }
}

extension RecordedPlayback {
    func backingURL(in directory: URL) throws -> URL? {
        guard let name = backingFilename else { return nil }
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains(":"),
              backingSourceStartSeconds.isFinite, backingSourceStartSeconds >= 0,
              backingOffsetSeconds.isFinite else {
            throw CaptureError.message("伴奏的文件或时间信息无效，原始素材未改动。")
        }
        let result = directory.appendingPathComponent(name).standardizedFileURL
        guard result.deletingLastPathComponent() == directory.standardizedFileURL else {
            throw CaptureError.message("伴奏文件不在当前录制目录。")
        }
        return result
    }
}

struct RecordingComposition {
    let asset: AVMutableComposition
    let duration: Double
    let videoComposition: AVVideoComposition?
    let audioTracks: [RecordingTrack: AVCompositionTrack]
    let edit: RecordingEdit

    var audioMix: AVAudioMix? { audioMix(for: edit) }

    func audioMix(for edit: RecordingEdit) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        mix.inputParameters = audioTracks.compactMap { kind, track in
            let gain: Double
            switch kind {
            case .guitar: gain = edit.guitarGain
            case .backing: gain = edit.backingGain
            case .metronome: gain = edit.metronomeGain
            case .video: return nil
            }
            let parameters = AVMutableAudioMixInputParameters(track: track)
            parameters.setVolume(Float(gain), at: .zero)
            return parameters
        }
        return mix
    }

    func playerItem() -> AVPlayerItem {
        let item = AVPlayerItem(asset: asset)
        item.audioMix = audioMix
        item.videoComposition = videoComposition
        return item
    }
}

enum RecordingComposer {
    private struct AudioSource {
        let track: AVAssetTrack
        let range: CMTimeRange
        let sourceStart: Double
        let offset: Double
    }

    static func raw(directory: URL, audioOffsetSeconds: Double, playback: RecordedPlayback?,
                    edit: RecordingEdit, previewLayout: ScoreOverlayPreviewLayout? = nil,
                    importedDirectory: URL? = nil, mode: RecordingMode = .video) async throws -> RecordingComposition {
        try Task.checkCancellation()
        let video = mode == .video ? AVURLAsset(url: directory.appendingPathComponent("video.mov")) : nil
        let guitar = AVURLAsset(url: directory.appendingPathComponent("guitar.caf"))
        // AVAssetTrack references its asset weakly, including while inserting segments asynchronously.
        var sourceAssets = [video, guitar].compactMap { $0 }
        defer { withExtendedLifetime(sourceAssets) {} }
        guard let guitarTrack = try await guitar.loadTracks(withMediaType: .audio).first else {
            throw CaptureError.message("缺少可读取的原始画面或音轨。")
        }
        let guitarRange = try await guitarTrack.load(.timeRange)
        let videoTrack = try await video?.loadTracks(withMediaType: .video).first
        guard mode == .audioOnly || videoTrack != nil else { throw CaptureError.message("无法读取原始画面。") }
        let videoRange = try await videoTrack?.load(.timeRange) ?? guitarRange
        _ = try AudioAlignment(offset: audioOffsetSeconds, audioDuration: guitarRange.duration.seconds,
                               videoDuration: videoRange.duration.seconds)
        var audio = [RecordingTrack.guitar: AudioSource(track: guitarTrack, range: guitarRange, sourceStart: 0,
            offset: audioOffsetSeconds + edit.guitarOffsetSeconds)]
        if let playback, let url = try playback.backingURL(in: directory) {
            let backing = AVURLAsset(url: url)
            sourceAssets.append(backing)
            guard let track = try await backing.loadTracks(withMediaType: .audio).first else {
                throw CaptureError.message("录制时的伴奏副本无法读取。")
            }
            audio[.backing] = AudioSource(track: track, range: try await track.load(.timeRange),
                sourceStart: playback.backingSourceStartSeconds,
                offset: playback.backingOffsetSeconds + edit.backingOffsetSeconds)
        }
        if let name = playback?.metronomeFilename {
            guard name == "metronome.caf", let offset = playback?.metronomeOffsetSeconds, offset.isFinite else {
                throw CaptureError.message("节拍器素材或对齐时间无效。")
            }
            let asset = AVURLAsset(url: directory.appendingPathComponent(name))
            sourceAssets.append(asset)
            guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
                throw CaptureError.message("无法读取节拍器音轨。")
            }
            audio[.metronome] = AudioSource(track: track, range: try await track.load(.timeRange),
                sourceStart: 0, offset: offset + edit.metronomeOffsetSeconds)
        }
        return try await compose(video: videoTrack, videoRange: videoRange, audio: audio,
                                 directory: directory, playback: playback, edit: edit, previewLayout: previewLayout,
                                 importedDirectory: importedDirectory)
    }

    static func rendered(source: URL, edit: RecordingEdit, playback: RecordedPlayback? = nil,
                         previewLayout: ScoreOverlayPreviewLayout? = nil, importedDirectory: URL? = nil, mode: RecordingMode = .video) async throws -> RecordingComposition {
        try Task.checkCancellation()
        let original = AVURLAsset(url: source)
        defer { withExtendedLifetime(original) {} }
        let video = try await original.loadTracks(withMediaType: .video).first
        let sound = try await original.loadTracks(withMediaType: .audio).first
        guard let clock = video ?? sound, mode == .audioOnly || video != nil else {
            throw CaptureError.message("无法读取原片的媒体轨道。")
        }
        let videoRange = try await clock.load(.timeRange)
        var audio: [RecordingTrack: AudioSource] = [:]
        var settings = edit
        if edit.timeline == nil { settings.guitarGain = 1 }
        if let track = sound {
            let range = try await track.load(.timeRange)
            // Older MP4-only edits played the baked-in mix at its original gain and offset.
            let shift = edit.timeline == nil ? 0 : edit.guitarOffsetSeconds
            audio[.guitar] = AudioSource(track: track, range: range, sourceStart: 0,
                offset: CMTimeSubtract(range.start, videoRange.start).seconds + shift)
        }
        return try await compose(video: video, videoRange: videoRange, audio: audio,
                                 directory: source.deletingLastPathComponent(), playback: playback, edit: settings,
                                 previewLayout: previewLayout, importedDirectory: importedDirectory)
    }

    private static func compose(video: AVAssetTrack?, videoRange: CMTimeRange, audio: [RecordingTrack: AudioSource],
                                directory: URL, playback: RecordedPlayback?, edit: RecordingEdit,
                                previewLayout: ScoreOverlayPreviewLayout?, importedDirectory: URL?) async throws -> RecordingComposition {
        let selection = try edit.selection(duration: videoRange.duration.seconds)
        let timeline = edit.timeline ?? .initial(selection: selection, hasAudio: audio[.guitar] != nil,
            hasBacking: audio[.backing] != nil, sourceDuration: videoRange.duration.seconds,
            hasVideo: video != nil, hasMetronome: audio[.metronome] != nil)
        try timeline.validate(sourceDuration: videoRange.duration.seconds)
        let composition = AVMutableComposition()
        var hasVideoGaps = false
        if let video {
            hasVideoGaps = try await insertPicture(video, videoRange: videoRange, timeline: timeline, into: composition)
        } else if timeline.clips.contains(where: { $0.track == .video }) {
            throw CaptureError.message("纯音频录制中没有画面素材。")
        }
        var tracks = [RecordingTrack: AVCompositionTrack]()
        for kind in [RecordingTrack.guitar, .backing, .metronome] {
            let clips = timeline.clips.filter { $0.track == kind }.sorted { $0.start < $1.start }
            guard let source = audio[kind] else {
                guard clips.isEmpty else { throw CaptureError.message("找不到时间线使用的音轨。") }
                continue
            }
            if let destination = try insertAudio(source, clips: clips, into: composition) {
                tracks[kind] = destination
            }
        }
        try Task.checkCancellation()
        let overlay: AVVideoComposition?
        if video != nil {
            overlay = try await RecordingScoreOverlay.videoComposition(for: composition, directory: directory,
                playback: playback, edit: edit, timeline: timeline, hasVideoGaps: hasVideoGaps, previewLayout: previewLayout,
                importedDirectory: importedDirectory)
        } else {
            overlay = nil
            guard !tracks.isEmpty else { throw CaptureError.message("当前剪辑范围内没有音频素材。") }
            let end = time(timeline.duration)
            if end > composition.duration {
                composition.insertEmptyTimeRange(CMTimeRange(start: composition.duration, end: end))
            }
        }
        return RecordingComposition(asset: composition, duration: timeline.duration, videoComposition: overlay,
                                    audioTracks: tracks, edit: edit)
    }

    private static func insertPicture(_ video: AVAssetTrack, videoRange: CMTimeRange, timeline: RecordingTimeline,
                                      into composition: AVMutableComposition) async throws -> Bool {
        guard let picture = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw CaptureError.message("无法创建视频轨道。")
        }
        picture.preferredTransform = try await video.load(.preferredTransform)
        var cursor = CMTime.zero
        var hasVideoGaps = false
        let videos = timeline.clips.filter { $0.track == .video }.sorted { $0.start < $1.start }
        // A real picture sample sets the dimensions and provides frames to the black-gap filter,
        // including when only audio remains. Scaling one sample avoids copying long stretches of video.
        func fillPictureGap(until boundary: CMTime) throws {
            guard boundary > cursor else { return }
            let gap = CMTimeSubtract(boundary, cursor)
            let sampleLength = CMTimeMinimum(CMTime(value: 1, timescale: 30), videoRange.duration)
            try picture.insertTimeRange(CMTimeRange(start: videoRange.start, duration: sampleLength), of: video, at: cursor)
            picture.scaleTimeRange(CMTimeRange(start: cursor, duration: sampleLength), toDuration: gap)
            hasVideoGaps = true
        }
        for clip in videos {
            let start = time(clip.start)
            let end = time(clip.end)
            try fillPictureGap(until: start)
            try picture.insertTimeRange(CMTimeRange(start: CMTimeAdd(videoRange.start, time(clip.sourceStart)),
                duration: CMTimeSubtract(end, start)), of: video, at: start)
            cursor = end
        }
        try fillPictureGap(until: time(timeline.duration))
        return hasVideoGaps
    }

    private static func insertAudio(_ source: AudioSource, clips: [RecordingClip],
                                    into composition: AVMutableComposition) throws -> AVMutableCompositionTrack? {
        let length = source.range.duration.seconds
        guard length.isFinite, length > 0, source.sourceStart.isFinite, source.sourceStart >= 0,
              source.sourceStart < length, source.offset.isFinite else {
            throw CaptureError.message("音轨起点或时间信息无效。")
        }
        var destination: AVMutableCompositionTrack?
        for clip in clips {
            let start = max(clip.sourceStart, source.offset)
            let end = min(clip.sourceStart + clip.duration, source.offset + length - source.sourceStart)
            guard end > start else { continue }
            if destination == nil {
                destination = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            }
            guard let destination else { throw CaptureError.message("无法创建独立音轨。") }
            let position = time(clip.start + (start - clip.sourceStart))
            let until = time(clip.start + (end - clip.sourceStart))
            guard until > position else { continue }
            try destination.insertTimeRange(CMTimeRange(
                start: CMTimeAdd(source.range.start, time(source.sourceStart + start - source.offset)),
                duration: CMTimeSubtract(until, position)), of: source.track, at: position)
        }
        return destination
    }

    private static func time(_ seconds: Double) -> CMTime {
        CMTime(seconds: seconds, preferredTimescale: 60_000)
    }
}
