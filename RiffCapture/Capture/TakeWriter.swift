import AVFoundation
import Darwin
import Foundation

/// CaptureService prepares files on its control queue, then hands the armed writer to the sample queue.
final class TakeWriter {
    let recordingID = UUID()
    let directory: URL
    let inputName: String
    let inputUID: String
    let isUSBInput: Bool
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioFile: AVAudioFile?
    private var firstVideoPTS: CMTime?
    private var lastVideoEnd: CMTime?
    private var firstAudioPTS: CMTime?
    private var audioFrames: Int64 = 0
    private var audioSampleRate: Double = 0
    private var audioChannels: UInt32 = 0
    private var failed = false
    private var recordingStartPTS: CMTime?
    private var videoDimensions: CMVideoDimensions?
    private var ownsVideoFile = false
    private var ownsAudioFile = false
    private var playback: RecordedPlayback?
    private let mode: RecordingMode
    private let metronomePlan: RecordingPlaybackPlan?
    private var scoreClickFile: AVAudioFile?
    var onStartupPhase: ((CaptureStartupTrace.Stage, CaptureStartupTrace.Edge) -> Void)?
    var hasSamples: Bool { firstVideoPTS != nil || audioFrames > 0 }

    init(directory: URL, inputName: String, inputUID: String, isUSBInput: Bool,
         startPTS: CMTime? = nil, playback: RecordedPlayback? = nil, mode: RecordingMode = .video,
         metronomePlan: RecordingPlaybackPlan? = nil) throws {
        self.directory = directory
        self.inputName = inputName
        self.inputUID = inputUID
        self.isUSBInput = isUSBInput
        recordingStartPTS = startPTS
        self.playback = playback
        self.mode = mode
        self.metronomePlan = metronomePlan
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for name in ["video.mov", "guitar.caf", "recording.mp4", "recording.m4a", "metronome.caf"] {
            guard !FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) else {
                throw CaptureError.message("录制目录已存在素材，请创建新录制。")
            }
        }
    }

    func append(_ sample: CMSampleBuffer, isVideo: Bool) throws {
        guard !failed, CMSampleBufferDataIsReady(sample) else { return }
        do {
            if isVideo {
                if mode == .video { try appendVideo(sample) }
            } else { try appendAudio(sample) }
        } catch {
            failed = true
            throw error
        }
    }

    func stopAcceptingSamples() {
        failed = true
    }

    func prepare(audioFormat: AVAudioFormat, videoDimensions: CMVideoDimensions?) throws {
        if mode == .video {
            guard let videoDimensions else { throw CaptureError.message("没有有效的视频尺寸。") }
            try openVideo(videoDimensions)
        }
        try openAudio(audioFormat)
        if let url = metronomePlan?.scoreClickURL { scoreClickFile = try AVAudioFile(forReading: url) }
    }

    func arm(at pts: CMTime) { recordingStartPTS = pts }

    /// Remove only files this writer opened and that have never received a media sample.
    func discardUnusedFiles() throws {
        func removeFile(_ name: String) throws {
            // unlink cannot recursively remove a directory if the destination was replaced.
            let path = directory.appendingPathComponent(name).path
            if unlink(path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
        if ownsVideoFile && firstVideoPTS == nil {
            if writer?.status == .writing { writer?.cancelWriting() }
            writer = nil
            videoInput = nil
            try removeFile("video.mov")
            ownsVideoFile = false
        }
        if ownsAudioFile && audioFrames == 0 {
            audioFile = nil
            try removeFile("guitar.caf")
            ownsAudioFile = false
        }
    }

    private func openVideo(_ dimensions: CMVideoDimensions) throws {
        let url = directory.appendingPathComponent("video.mov")
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw CaptureError.message("录制目录已存在录像，请创建新录制。")
        }
        onStartupPhase?(.h264Create, .begin)
        let assetWriter = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer = assetWriter
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: dimensions.width,
            AVVideoHeightKey: dimensions.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 8_000_000]
        ])
        input.expectsMediaDataInRealTime = true
        guard assetWriter.canAdd(input) else { throw CaptureError.message("设备不支持当前录像格式。") }
        assetWriter.add(input)
        onStartupPhase?(.h264Create, .end)
        onStartupPhase?(.h264Start, .begin)
        let started = assetWriter.startWriting()
        onStartupPhase?(.h264Start, .end)
        guard started else { throw assetWriter.error ?? CaptureError.message("无法开始写入视频。") }
        ownsVideoFile = true
        videoDimensions = dimensions
        videoInput = input
    }

    private func openAudio(_ format: AVAudioFormat) throws {
        guard format.commonFormat != .otherFormat else { throw CaptureError.message("当前设备没有输出可保存的 PCM 音频。") }
        let url = directory.appendingPathComponent("guitar.caf")
        onStartupPhase?(.cafOpen, .begin)
        // AVAudioFile(forWriting:) may truncate an existing file. Reserve this path exclusively first.
        try Data().write(to: url, options: .withoutOverwriting)
        ownsAudioFile = true
        audioFile = try AVAudioFile(forWriting: url,
                                    settings: format.settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        onStartupPhase?(.cafOpen, .end)
    }

    private func appendVideo(_ sample: CMSampleBuffer) throws {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isValid, pts.isNumeric else { throw CaptureError.message("摄像头没有提供有效时间戳。") }
        if let recordingStartPTS, pts < recordingStartPTS { return }
        if firstVideoPTS == nil {
            guard let format = CMSampleBufferGetFormatDescription(sample) else {
                throw CaptureError.message("无法读取摄像头格式。")
            }
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            if writer == nil { try openVideo(dimensions) }
            guard videoDimensions?.width == dimensions.width, videoDimensions?.height == dimensions.height else {
                throw CaptureError.message("摄像头画面尺寸在准备后发生变化，请重新准备。")
            }
        }
        guard let writer, let videoInput, writer.status == .writing else {
            throw writer?.error ?? CaptureError.message("视频写入已停止，已有原文件保留。")
        }
        // Skipping an overloaded frame preserves the original PTS and does not shorten the timeline.
        guard videoInput.isReadyForMoreMediaData else { return }
        if firstVideoPTS == nil {
            onStartupPhase?(.videoStartSession, .begin)
            writer.startSession(atSourceTime: pts)
            onStartupPhase?(.videoStartSession, .end)
            onStartupPhase?(.firstVideoAppend, .begin)
        }
        let appended = videoInput.append(sample)
        if firstVideoPTS == nil { onStartupPhase?(.firstVideoAppend, .end) }
        guard appended else { throw writer.error ?? CaptureError.message("视频写入失败。") }
        if firstVideoPTS == nil { firstVideoPTS = pts }
        let sampleDuration = CMSampleBufferGetDuration(sample)
        let duration = sampleDuration.isNumeric && sampleDuration.seconds > 0 ? sampleDuration : CMTime(value: 1, timescale: 30)
        lastVideoEnd = CMTimeAdd(pts, duration)
    }

    private func appendAudio(_ sample: CMSampleBuffer) throws {
        guard let description = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              stream.pointee.mFormatID == kAudioFormatLinearPCM,
              let format = AVAudioFormat(streamDescription: stream),
              format.commonFormat != .otherFormat else {
            throw CaptureError.message("当前设备没有输出可保存的 PCM 音频。")
        }
        let frames = CMSampleBufferGetNumSamples(sample)
        let originalPTS = CMSampleBufferGetPresentationTimeStamp(sample)
        guard originalPTS.isValid, originalPTS.isNumeric, frames > 0, frames <= Int(Int32.max) else {
            throw CaptureError.message("录音没有提供有效的采样时间信息。")
        }
        let skipped = RecordingSampleGate.framesToSkip(start: recordingStartPTS, samplePTS: originalPTS,
                                                      frameCount: frames, sampleRate: format.sampleRate)
        guard skipped < frames else { return }
        let frameCount = frames - skipped
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            throw CaptureError.message("无法分配录音缓冲。")
        }
        buffer.frameLength = buffer.frameCapacity
        let result = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: Int32(skipped), frameCount: Int32(frameCount), into: buffer.mutableAudioBufferList)
        guard result == noErr else { throw CaptureError.message("复制录音缓冲失败（\(result)）。") }
        let pts = CMTimeAdd(originalPTS, CMTime(seconds: Double(skipped) / format.sampleRate, preferredTimescale: 600_000_000))
        if audioFile == nil { try openAudio(format) }
        guard let audioFile, audioFile.processingFormat == format else {
            throw CaptureError.message("录音格式已改变，已停止并保留此前片段。")
        }
        if firstAudioPTS == nil {
            firstAudioPTS = pts
            audioSampleRate = format.sampleRate
            audioChannels = format.channelCount
        }
        if let start = firstAudioPTS {
            let expected = Double(audioFrames) / audioSampleRate
            let actual = CMTimeSubtract(pts, start).seconds
            guard abs(actual - expected) < 0.05 else {
                throw CaptureError.message("录音时间轴出现中断，已停止并保留此前片段。")
            }
        }
        if audioFrames == 0 { onStartupPhase?(.firstAudioWrite, .begin) }
        try audioFile.write(from: buffer)
        if audioFrames == 0 { onStartupPhase?(.firstAudioWrite, .end) }
        audioFrames += Int64(frameCount)
    }

    func finish(warning: String?, completion: @escaping (Result<CapturedTake, Error>) -> Void) {
        // Releasing AVAudioFile closes and flushes its CAF header before export reads it.
        audioFile = nil
        var preparationError: Error?
        do { try discardUnusedFiles() } catch { preparationError = error }
        guard let origin = (mode == .video ? firstVideoPTS : firstAudioPTS) else {
            completion(.failure(preparationError ?? writer?.error ?? CaptureError.message("录制太短或没有收到输入，已有原文件保留。")))
            return
        }
        let offset = firstAudioPTS.map { CMTimeSubtract($0, origin).seconds } ?? 0
        let transportOffset = recordingStartPTS.map { CMTimeSubtract($0, origin).seconds } ?? 0
        if var metadata = playback {
            metadata.backingOffsetSeconds = transportOffset
            metadata.scoreStartSeconds = metadata.scoreStartSeconds.map { _ in -transportOffset }
            if metronomePlan != nil {
                metadata.metronomeFilename = "metronome.caf"
                metadata.metronomeOffsetSeconds = transportOffset
            }
            playback = metadata
        }
        if let firstAudioPTS, audioFrames > 0 {
            let timing = Timing(
                mode: mode, videoStartPTS: firstVideoPTS?.seconds, audioStartPTS: firstAudioPTS.seconds,
                audioOffsetSeconds: offset, sampleRate: audioSampleRate, channels: audioChannels,
                audioFrames: audioFrames, inputName: inputName, isUSBInput: isUSBInput, warning: warning,
                playback: playback
            )
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(timing).write(to: directory.appendingPathComponent("timing.json"), options: .atomic)
            } catch {
                preparationError = CaptureError.message("时间戳文件保存失败，原始素材已保留：\(error.localizedDescription)")
            }
        } else {
            preparationError = CaptureError.message(mode == .video ? "没有收到录音数据，已保留无声视频。请检查音源后重试。" : "没有收到可保存的录音数据。请检查音源后重试。")
        }
        func export(_ duration: Double) {
            Task { [self] in
                do {
                    if let metronomePlan {
                        try RecordingMetronome.saveTrack(in: directory, seconds: duration - transportOffset,
                                                         plan: metronomePlan, scoreClick: scoreClickFile)
                    }
                    let duration = try await TakeExporter.export(directory: directory, audioOffsetSeconds: offset, playback: playback, mode: mode)
                    completion(.success(CapturedTake(directory: directory,
                        videoURL: mode == .video ? directory.appendingPathComponent("video.mov") : nil,
                        audioURL: directory.appendingPathComponent("guitar.caf"), outputURL: directory.appendingPathComponent(mode.outputFilename),
                        duration: duration, inputName: inputName, isUSBInput: isUSBInput, audioOffsetSeconds: offset,
                        warning: warning, playback: playback, mode: mode)))
                } catch { completion(.failure(error)) }
            }
        }
        if mode == .audioOnly {
            if let preparationError { completion(.failure(preparationError)); return }
            export(Double(audioFrames) / audioSampleRate)
            return
        }
        guard let writer, let videoInput, let lastVideoEnd, writer.status == .writing else {
            completion(.failure(writer?.error ?? CaptureError.message("视频收尾失败，原文件已保留。")))
            return
        }
        // Metadata failure must not cancelWriting(), which deletes the captured video.
        let finishingError = preparationError
        writer.endSession(atSourceTime: lastVideoEnd)
        videoInput.markAsFinished()
        writer.finishWriting {
            guard writer.status == .completed else {
                completion(.failure(writer.error ?? CaptureError.message("视频收尾失败，原文件已保留。")))
                return
            }
            if let finishingError {
                completion(.failure(finishingError))
                return
            }
            export(CMTimeSubtract(lastVideoEnd, origin).seconds)
        }
    }

    private struct Timing: Codable {
        let mode: RecordingMode
        let videoStartPTS: Double?
        let audioStartPTS: Double
        let audioOffsetSeconds: Double
        let sampleRate: Double
        let channels: UInt32
        let audioFrames: Int64
        let inputName: String
        let isUSBInput: Bool
        let warning: String?
        let playback: RecordedPlayback?
    }
}

enum RecordingSampleGate {
    static func framesToSkip(start: CMTime?, samplePTS: CMTime, frameCount: Int, sampleRate: Double) -> Int {
        guard let start, samplePTS < start else { return 0 }
        let seconds = CMTimeSubtract(start, samplePTS).seconds
        let frames = ceil(seconds * sampleRate - 0.000001)
        if frames >= Double(frameCount) { return frameCount }
        return max(0, Int(frames))
    }
}
