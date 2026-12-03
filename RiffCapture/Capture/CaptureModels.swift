import AVFoundation
import Darwin
import Foundation

enum CapturePhase: String {
    case idle, preparing, ready, countingIn, recording, finishing, failed
}

enum CaptureAudioSource: String, CaseIterable, Identifiable {
    case builtInMicrophone, usb

    var id: String { rawValue }
}

struct CapturedTake {
    let directory: URL
    let videoURL: URL
    let audioURL: URL
    let outputURL: URL
    let duration: Double
    let inputName: String
    let isUSBInput: Bool
    let audioOffsetSeconds: Double
    let warning: String?
    var playback: RecordedPlayback? = nil
}

struct RecordedPlayback: Codable, Equatable {
    let backingFilename: String?
    let backingDisplayName: String?
    let backingSourceStartSeconds: Double
    let backingOffsetSeconds: Double
    let countInBars: Int
    let bpm: Double
    let beatsPerBar: Int
    let beatUnit: Int
    // Score time at video frame zero, measured on the capture clock after the count-in.
    var scoreStartSeconds: Double? = nil
}

enum CaptureError: LocalizedError {
    case message(String)
    case cancelled

    var errorDescription: String? {
        switch self {
        case .message(let message): return message
        case .cancelled: return "已取消录制。"
        }
    }
}

/// Offsets refer to the capture session's sample timestamps, never wall-clock time.
struct AudioAlignment {
    let sourceStart: Double
    let destinationStart: Double
    let duration: Double

    init(offset: Double, audioDuration: Double, videoDuration: Double) throws {
        guard offset.isFinite, audioDuration.isFinite, videoDuration.isFinite,
              audioDuration > 0, videoDuration > 0 else {
            throw CaptureError.message("音视频时间信息无效，原文件已保留。")
        }
        sourceStart = max(0, -offset)
        destinationStart = max(0, offset)
        duration = min(audioDuration - sourceStart, videoDuration - destinationStart)
        guard duration > 0 else {
            throw CaptureError.message("没有重叠的音视频片段，请重新录制。原文件已保留。")
        }
    }
}

enum TakeExporter {
    static func export(directory: URL, audioOffsetSeconds: Double, playback: RecordedPlayback? = nil) async throws -> Double {
        let output = directory.appendingPathComponent("recording.mp4")
        guard !FileManager.default.fileExists(atPath: output.path) else {
            throw CaptureError.message("录制成品已经存在，不能覆盖原片。")
        }
        let prepared = try await RecordingComposer.raw(directory: directory, audioOffsetSeconds: audioOffsetSeconds,
                                                       playback: playback, edit: .initial(playback: playback))
        let temporary = try await render(prepared, in: directory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: temporary, to: output)
        return prepared.duration
    }

    static func trim(source: URL, destination: URL, start: Double, end: Double) async throws {
        guard source.standardizedFileURL != destination.standardizedFileURL else {
            throw CaptureError.message("裁剪副本不能覆盖原片。")
        }
        let prepared = try await RecordingComposer.rendered(source: source,
            edit: RecordingEdit(startSeconds: start, endSeconds: end))
        let temporary = try await render(prepared, in: destination.deletingLastPathComponent())
        defer { try? FileManager.default.removeItem(at: temporary) }
        try Task.checkCancellation()
        try replaceFile(at: destination, with: temporary)
    }

    static func composition(directory: URL, audioOffsetSeconds: Double?, playback: RecordedPlayback?,
                            edit: RecordingEdit, previewLayout: ScoreOverlayPreviewLayout? = nil,
                            importedDirectory: URL? = nil) async throws -> RecordingComposition {
        if let audioOffsetSeconds {
            return try await RecordingComposer.raw(directory: directory, audioOffsetSeconds: audioOffsetSeconds,
                                                    playback: playback, edit: edit, previewLayout: previewLayout,
                                                    importedDirectory: importedDirectory)
        }
        return try await RecordingComposer.rendered(source: directory.appendingPathComponent("recording.mp4"),
                                                    edit: edit, playback: playback, previewLayout: previewLayout,
                                                    importedDirectory: importedDirectory)
    }

    static func saveEdit(directory: URL, audioOffsetSeconds: Double?, playback: RecordedPlayback?,
                         edit: RecordingEdit, importedDirectory: URL? = nil) async throws {
        let files = FileManager.default
        let staged = directory.appendingPathComponent(".edit-\(UUID().uuidString)", isDirectory: true)
        let destination = RecordingEdit.outputDirectory(in: directory)
        try files.createDirectory(at: staged, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: staged) }
        var stagedScore: URL?
        if edit.importedScore != nil {
            let source = RecordingScoreOverlay.sourceDirectory(in: directory, edit: edit, importedDirectory: importedDirectory)
            stagedScore = try RecordingScoreOverlay.snapshot(source: source, in: staged)
        }
        let prepared = try await composition(directory: directory, audioOffsetSeconds: audioOffsetSeconds,
                                             playback: playback, edit: edit, importedDirectory: stagedScore)
        let temporary = try await render(prepared, in: directory)
        defer { try? files.removeItem(at: temporary) }
        try files.moveItem(at: temporary, to: staged.appendingPathComponent("edited.mp4"))
        try JSONEncoder().encode(edit).write(to: staged.appendingPathComponent("edit.json"))

        try Task.checkCancellation()
        if files.fileExists(atPath: destination.path) {
            let values = try destination.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let names = Set(try files.contentsOfDirectory(atPath: destination.path))
            guard values.isDirectory == true, values.isSymbolicLink != true,
                  names.subtracting([RecordingScoreOverlay.folder]) == ["edit.json", "edited.mp4"] else {
                throw CaptureError.message("编辑目录包含其他文件，无法替换。")
            }
            if names.contains(RecordingScoreOverlay.folder) {
                let folder = destination.appendingPathComponent(RecordingScoreOverlay.folder)
                let info = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                guard info.isDirectory == true, info.isSymbolicLink != true else {
                    throw CaptureError.message("已有编辑版的谱面目录无效。")
                }
                for file in try files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                    let name = file.lastPathComponent
                    guard name == "manifest.json" || name.range(of: #"^tile-[0-9]+\.png$"#, options: .regularExpression) != nil else {
                        throw CaptureError.message("已有谱面目录包含其他文件，无法替换。")
                    }
                    try requireRegularFileIfPresent(file)
                }
            }
            try requireRegularFileIfPresent(destination.appendingPathComponent("edit.json"))
            try requireRegularFileIfPresent(destination.appendingPathComponent("edited.mp4"))
            // Publish video and settings as one APFS directory swap. The defer then clears the old pair.
            guard renamex_np(staged.path, destination.path, UInt32(RENAME_SWAP)) == 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
        } else {
            try files.moveItem(at: staged, to: destination)
        }
    }

    private static func render(_ prepared: RecordingComposition, in directory: URL) async throws -> URL {
        try Task.checkCancellation()
        guard let exporter = AVAssetExportSession(asset: prepared.asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw CaptureError.message("当前设备不能导出 MP4。原文件已保留。")
        }
        let temporary = directory.appendingPathComponent(".export-\(UUID().uuidString).mp4")
        exporter.outputURL = temporary
        exporter.outputFileType = .mp4
        exporter.audioMix = prepared.audioMix
        exporter.videoComposition = prepared.videoComposition
        exporter.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: prepared.duration, preferredTimescale: 60_000))
        exporter.shouldOptimizeForNetworkUse = true
        do {
            await withTaskCancellationHandler {
                await exporter.export()
            } onCancel: {
                exporter.cancelExport()
            }
            try Task.checkCancellation()
            guard exporter.status == .completed else {
                throw exporter.error ?? CaptureError.message("导出没有完成，原素材和上次导出仍保留。")
            }
            return temporary
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private static func replaceFile(at destination: URL, with temporary: URL) throws {
        let files = FileManager.default
        try requireRegularFileIfPresent(destination)
        if files.fileExists(atPath: destination.path) {
            _ = try files.replaceItemAt(destination, withItemAt: temporary, options: .usingNewMetadataOnly)
        } else {
            try files.moveItem(at: temporary, to: destination)
        }
    }

    private static func requireRegularFileIfPresent(_ url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw CaptureError.message("导出目标不是普通文件，原文件未改动。")
        }
    }
}
