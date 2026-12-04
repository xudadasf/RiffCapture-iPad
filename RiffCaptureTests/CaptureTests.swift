import AVFoundation
import XCTest
@testable import RiffCapture

final class CaptureTests: XCTestCase {
    func testAudioOnlyDoesNotQueryOrRequestCameraPermission() async {
        var checked: [AVMediaType] = []
        let permissions = await CaptureService.permissions(for: .audioOnly) { type in
            checked.append(type)
            return type == .audio
        }
        XCTAssertEqual(checked, [.audio])
        XCTAssertNil(permissions.camera)
        XCTAssertTrue(permissions.audio)
    }

    func testAudioArrivingLaterPreservesLeadingVideo() throws {
        let plan = try AudioAlignment(offset: 0.2, audioDuration: 3, videoDuration: 2)
        XCTAssertEqual(plan.sourceStart, 0)
        XCTAssertEqual(plan.destinationStart, 0.2, accuracy: 0.00001)
        XCTAssertEqual(plan.duration, 1.8, accuracy: 0.00001)
    }

    func testAudioArrivingEarlierTrimsOnlyExport() throws {
        let plan = try AudioAlignment(offset: -0.2, audioDuration: 3, videoDuration: 2)
        XCTAssertEqual(plan.sourceStart, 0.2, accuracy: 0.00001)
        XCTAssertEqual(plan.destinationStart, 0)
        XCTAssertEqual(plan.duration, 2)
    }

    func testShortAudioDoesNotExtendPastAvailableSamples() throws {
        let plan = try AudioAlignment(offset: -0.2, audioDuration: 1, videoDuration: 5)
        XCTAssertEqual(plan.duration, 0.8, accuracy: 0.00001)
    }

    func testNonOverlappingOrInvalidTimestampsFail() {
        for values in [(2.0, 1.0, 1.0), (-2.0, 1.0, 1.0), (Double.nan, 1.0, 1.0), (0.0, 0.0, 1.0)] {
            XCTAssertThrowsError(try AudioAlignment(offset: values.0, audioDuration: values.1, videoDuration: values.2))
        }
    }

    func testPositiveOffsetInRealMP4KeepsToneAtCaptureTime() async throws {
        try await checkExport(offset: 0.1, expectedTone: 0.3)
    }

    func testNegativeOffsetInRealMP4TrimsEarlyAudioWithoutChangingRawFile() async throws {
        try await checkExport(offset: -0.1, expectedTone: 0.1)
    }

    func testTrimRetainsOriginalAndCanReplacePreviousClip() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await makeVideo(at: directory.appendingPathComponent("video.mov"))
        try makeAudio(at: directory.appendingPathComponent("guitar.caf"))
        _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0)
        let source = directory.appendingPathComponent("recording.mp4")
        let clip = directory.appendingPathComponent("trimmed.mp4")
        let original = try Data(contentsOf: source)

        try await TakeExporter.trim(source: source, destination: clip, start: 0.1, end: 0.5)
        let initial = AVURLAsset(url: clip)
        let initialDuration = try await initial.load(.duration).seconds
        let videoTracks = try await initial.loadTracks(withMediaType: .video)
        let audioTracks = try await initial.loadTracks(withMediaType: .audio)
        XCTAssertEqual(initialDuration, 0.4, accuracy: 0.04)
        XCTAssertEqual(videoTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)

        do {
            try await TakeExporter.trim(source: source, destination: clip, start: 0.5, end: 0.1)
            XCTFail("An inverted selection must fail")
        } catch {}
        let retainedDuration = try await AVURLAsset(url: clip).load(.duration).seconds
        XCTAssertEqual(retainedDuration, initialDuration)

        try await TakeExporter.trim(source: source, destination: clip, start: 0.15, end: 0.45)
        let editedDuration = try await AVURLAsset(url: clip).load(.duration).seconds
        XCTAssertEqual(editedDuration, 0.3, accuracy: 0.04)
        XCTAssertEqual(try Data(contentsOf: source), original)
    }

    func testExporterRejectsMissingTracks() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        do {
            _ = try await TakeExporter.export(directory: directory, audioOffsetSeconds: 0)
            XCTFail("Missing source assets must not produce a successful recording")
        } catch { }
    }

    func testWriterDoesNotOverwriteExistingRecording() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let existing = directory.appendingPathComponent("guitar.caf")
        let data = Data("existing take".utf8)
        try data.write(to: existing)
        XCTAssertThrowsError(try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: false))
        XCTAssertEqual(try Data(contentsOf: existing), data)
    }

    @MainActor
    func testStartBeforePreviewReturnsFailureInsteadOfLeavingPendingRecording() async throws {
        let service = CaptureService()
        let rejected = expectation(description: "Start rejection reaches the recording library")
        service.onRecordingFinished = { result in
            if case .success = result { XCTFail("An unprepared capture must reject start") }
            rejected.fulfill()
        }
        service.startRecording(in: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        await fulfillment(of: [rejected], timeout: 3)
        XCTAssertEqual(service.phase, .idle)
    }

    func testTimingMetadataFailureStillFinalizesReadableOriginalVideo() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try await populatedWriter(in: directory, includeAudio: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("timing.json"), withIntermediateDirectories: false)
        let result = await finish(writer)
        if case .success = result { XCTFail("A timing metadata failure must be reported") }
        let video = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let tracks = try await video.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let duration = try await video.load(.duration)
        XCTAssertGreaterThan(duration.seconds, 0)
        let audio = try AVAudioFile(forReading: directory.appendingPathComponent("guitar.caf"))
        XCTAssertGreaterThan(audio.length, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("recording.mp4").path))
    }

    func testMissingAudioKeepsReadableVideoInsteadOfDeletingIt() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try await populatedWriter(in: directory, includeAudio: false)
        let result = await finish(writer)
        if case .success = result { XCTFail("A recording without audio must not be accepted") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("guitar.caf").path))
        let video = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let tracks = try await video.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
    }

    private func finish(_ writer: TakeWriter) async -> Result<CapturedTake, Error> {
        await withCheckedContinuation { continuation in
            writer.finish(warning: nil) { continuation.resume(returning: $0) }
        }
    }

    private func populatedWriter(in directory: URL, includeAudio: Bool) async throws -> TakeWriter {
        let source = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: source) }
        try await makeVideo(at: source.appendingPathComponent("source.mov"))
        let writer = try TakeWriter(directory: directory, inputName: "Synthetic input", inputUID: "test", isUSBInput: false)
        if !includeAudio {
            try writer.prepare(audioFormat: XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)),
                               videoDimensions: CMVideoDimensions(width: 64, height: 48))
            writer.arm(at: .zero)
        }
        let video = AVURLAsset(url: source.appendingPathComponent("source.mov"))
        let videoTracks = try await video.loadTracks(withMediaType: .video)
        let videoReader = try AVAssetReader(asset: video)
        let frames = try AVAssetReaderTrackOutput(track: XCTUnwrap(videoTracks.first), outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        videoReader.add(frames)
        XCTAssertTrue(videoReader.startReading())
        while let frame = frames.copyNextSampleBuffer() {
            try writer.append(frame, isVideo: true)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        if includeAudio {
            try makeAudio(at: source.appendingPathComponent("source.caf"))
            let audio = AVURLAsset(url: source.appendingPathComponent("source.caf"))
            let audioTracks = try await audio.loadTracks(withMediaType: .audio)
            let audioReader = try AVAssetReader(asset: audio)
            let buffers = try AVAssetReaderTrackOutput(track: XCTUnwrap(audioTracks.first), outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
            ])
            audioReader.add(buffers)
            XCTAssertTrue(audioReader.startReading())
            while let buffer = buffers.copyNextSampleBuffer() { try writer.append(buffer, isVideo: false) }
        }
        return writer
    }

    private func checkExport(offset: Double, expectedTone: Double) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await makeVideo(at: directory.appendingPathComponent("video.mov"))
        try makeAudio(at: directory.appendingPathComponent("guitar.caf"))
        let originalAudio = try Data(contentsOf: directory.appendingPathComponent("guitar.caf"))
        let originalVideo = try Data(contentsOf: directory.appendingPathComponent("video.mov"))
        let duration = try await TakeExporter.export(directory: directory, audioOffsetSeconds: offset)
        XCTAssertEqual(duration, 0.6, accuracy: 0.01)
        let output = AVURLAsset(url: directory.appendingPathComponent("recording.mp4"))
        let pictureTracks = try await output.loadTracks(withMediaType: .video)
        let audioTracks = try await output.loadTracks(withMediaType: .audio)
        XCTAssertEqual(pictureTracks.count, 1)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("guitar.caf")), originalAudio)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("video.mov")), originalVideo)
        let rawVideo = AVURLAsset(url: directory.appendingPathComponent("video.mov"))
        let rawAudioTracks = try await rawVideo.loadTracks(withMediaType: .audio)
        XCTAssertTrue(rawAudioTracks.isEmpty)
        let toneTime = try firstTone(in: output, track: XCTUnwrap(audioTracks.first))
        XCTAssertEqual(toneTime, expectedTone, accuracy: 0.025)
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeAudio(at url: URL) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let audio = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 38_400))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = frame < 9_600 ? 0 : Float(sin(Double(frame) * 2 * .pi * 440 / 48_000) * 0.5)
        }
        try audio.write(from: buffer)
    }

    private func makeVideo(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 64, kCVPixelBufferHeightKey as String: 48
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for frame in 0..<18 {
            let deadline = Date().addingTimeInterval(5)
            while !input.isReadyForMoreMediaData && writer.status == .writing && Date() < deadline {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            guard input.isReadyForMoreMediaData else { throw CaptureError.message("Test writer stalled") }
            var pixel: CVPixelBuffer?
            let pool = try XCTUnwrap(adaptor.pixelBufferPool)
            XCTAssertEqual(CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel), kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), Int32(32 + frame), CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            XCTAssertTrue(adaptor.append(buffer, withPresentationTime: CMTime(value: Int64(frame), timescale: 30)))
        }
        writer.endSession(atSourceTime: CMTime(value: 18, timescale: 30))
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
    }

    private func firstTone(in asset: AVAsset, track: AVAssetTrack) throws -> Double {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsNonInterleaved: false
        ])
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? CaptureError.message("Test reader failed") }
        while let sample = output.copyNextSampleBuffer() {
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description))
            let format = try XCTUnwrap(AVAudioFormat(streamDescription: stream))
            let frames = CMSampleBufferGetNumSamples(sample)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
            buffer.frameLength = buffer.frameCapacity
            XCTAssertEqual(CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: buffer.mutableAudioBufferList), noErr)
            let values = try XCTUnwrap(buffer.floatChannelData)[0]
            for frame in 0..<frames where abs(values[frame]) > 0.03 {
                return CMSampleBufferGetPresentationTimeStamp(sample).seconds + Double(frame) / format.sampleRate
            }
        }
        throw CaptureError.message("Exported audio contained no test tone")
    }
}
