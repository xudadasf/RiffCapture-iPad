import AVFoundation
import XCTest
@testable import RiffCapture

final class RecordingTransportTests: XCTestCase {
    func testTempoChangeWithinOpeningBeatSetsAudibleCountAndDisplayedBeatAtTheSameFrames() throws {
        let boundaries = [0.0, 0.75, 1.75, 2.75, 3.75]
        var plan = RecordingPlaybackPlan()
        plan.scoreCountInBoundaries = boundaries
        try plan.validate()
        let bar = try RecordingMetronome.makeBar(boundaries: plan.countInBoundaries)
        let samples = try XCTUnwrap(bar.floatChannelData?[0])
        let rate = bar.format.sampleRate
        XCTAssertEqual(bar.frameLength, AVAudioFrameCount(3.75 * rate))
        let schedule = RecordingSchedule(plan: plan, countInDuration: Double(bar.frameLength) / rate, nowHostTime: 0)
        for (index, seconds) in boundaries.dropLast().enumerated() {
            let frame = Int(seconds * rate)
            XCTAssertGreaterThan(abs(samples[frame + 1]), 0.03)
            let hostTime = schedule.countInStartHostTime + AVAudioTime.hostTime(forSeconds: seconds)
            XCTAssertEqual(schedule.countInBeat(at: hostTime), index + 1)
            if index > 0 { XCTAssertEqual(schedule.countInBeat(at: hostTime - 1), index) }
        }
        XCTAssertEqual(samples[Int(0.5 * rate) + 1], 0)
        XCTAssertNil(schedule.countInBeat(at: schedule.recordingStartHostTime))
        plan.countInEnabled = false
        let noCount = RecordingSchedule(plan: plan, countInDuration: 0, nowHostTime: 0)
        XCTAssertEqual(noCount.recordingStartHostTime, noCount.countInStartHostTime)
        XCTAssertNil(noCount.countInBeat(at: noCount.recordingStartHostTime))
    }

    func testSixEightCountInUsesQuarterTempoAndSharesOneBoundary() throws {
        let plan = RecordingPlaybackPlan(bpm: 120, beatsPerBar: 6, beatUnit: 8, countInEnabled: true)
        let bar = try RecordingMetronome.makeBar(bpm: plan.bpm, beatsPerBar: plan.beatsPerBar, beatUnit: plan.beatUnit)
        let duration = Double(bar.frameLength) / bar.format.sampleRate
        let schedule = RecordingSchedule(plan: plan, countInDuration: duration, nowHostTime: AVAudioTime.hostTime(forSeconds: 10))
        XCTAssertEqual(duration, 1.5, accuracy: 0.000001)
        XCTAssertEqual(schedule.countInBeat(at: schedule.countInStartHostTime), 1)
        XCTAssertEqual(schedule.countInBeat(at: schedule.recordingStartHostTime - 1), 6)
        XCTAssertNil(schedule.countInBeat(at: schedule.recordingStartHostTime))
        XCTAssertEqual(schedule.elapsed(at: schedule.recordingStartHostTime), 0)
        XCTAssertEqual(schedule.elapsed(at: schedule.recordingStartHostTime + AVAudioTime.hostTime(forSeconds: 0.5)), 0.5, accuracy: 0.000001)
    }

    func testDisabledCountInStillHasScheduledFutureStart() {
        let plan = RecordingPlaybackPlan(countInEnabled: false)
        let schedule = RecordingSchedule(plan: plan, countInDuration: 0, nowHostTime: 1_000)
        XCTAssertEqual(schedule.countInStartHostTime, schedule.recordingStartHostTime)
        XCTAssertGreaterThan(schedule.recordingStartHostTime, 1_000)
        XCTAssertNil(schedule.countInBeat(at: schedule.recordingStartHostTime))
    }

    func testAudioGateExcludesCountInAndClipsCrossingBufferAtSampleBoundary() {
        let start = CMTime(seconds: 1, preferredTimescale: 48_000)
        XCTAssertEqual(RecordingSampleGate.framesToSkip(start: start, samplePTS: .zero, frameCount: 1_024, sampleRate: 48_000), 1_024)
        XCTAssertEqual(RecordingSampleGate.framesToSkip(start: start, samplePTS: CMTime(value: 47_760, timescale: 48_000), frameCount: 480, sampleRate: 48_000), 240)
        XCTAssertEqual(RecordingSampleGate.framesToSkip(start: start, samplePTS: start, frameCount: 480, sampleRate: 48_000), 0)
        XCTAssertEqual(RecordingSampleGate.framesToSkip(start: nil, samplePTS: .zero, frameCount: 480, sampleRate: 48_000), 0)
    }

    func testRealWriterKeepsOnlyPostCountInPCMFromCrossingBuffer() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: true)
        try prepare(writer)
        writer.arm(at: CMTime(value: 48_000, timescale: 48_000))
        let earlier = try audioSample(firstFrame: 46_560, count: 480, values: Array(repeating: 0.75, count: 480))
        try writer.append(earlier, isVideo: false)
        XCTAssertFalse(writer.hasSamples)
        let crossing = try audioSample(firstFrame: 47_760, count: 480,
                                       values: Array(repeating: 0.75, count: 240) + Array(repeating: 0.25, count: 240))
        try writer.append(crossing, isVideo: false)
        XCTAssertTrue(writer.hasSamples)
        let result: Result<CapturedTake, Error> = await withCheckedContinuation { continuation in
            writer.finish(warning: nil) { continuation.resume(returning: $0) }
        }
        if case .success = result { XCTFail("Audio without video must not be marked complete") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("video.mov").path))
        let raw = try AVAudioFile(forReading: directory.appendingPathComponent("guitar.caf"))
        XCTAssertEqual(raw.length, 240)
        let samples = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: raw.processingFormat, frameCapacity: 240))
        try raw.read(into: samples)
        let values = try XCTUnwrap(samples.floatChannelData?[0])
        for index in 0..<240 { XCTAssertEqual(values[index], 0.25, accuracy: 0.00001) }
    }

    func testDelayedFirstVideoKeepsAudioAndBackingAlignedToScheduledStart() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writePulse(to: directory.appendingPathComponent("backing.wav"), sampleRate: 44_100, pulseStart: 0.1)
        let playback = RecordedPlayback(backingFilename: "backing.wav", backingDisplayName: "Fixture",
            backingSourceStartSeconds: 0.1, backingOffsetSeconds: 0,
            countInBars: 1, bpm: 120, beatsPerBar: 4, beatUnit: 4, scoreStartSeconds: 0)
        let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: true, playback: playback)
        var stages: [CaptureStartupTrace.Stage] = []
        writer.onStartupPhase = { stage, edge in if edge == .begin { stages.append(stage) } }
        try prepare(writer)
        writer.arm(at: CMTime(value: 1, timescale: 1))
        try writer.append(videoSample(milliseconds: 960), isVideo: true)
        XCTAssertFalse(writer.hasSamples)
        XCTAssertEqual(stages, [.h264Create, .h264Start, .cafOpen])

        let frames = 32_000
        try writer.append(audioSample(firstFrame: 47_520, count: frames,
                                      values: Array(repeating: 0.25, count: frames)), isVideo: false)
        for index in 0..<12 {
            try writer.append(videoSample(milliseconds: 1_040 + index * 40), isVideo: true)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let result: Result<CapturedTake, Error> = await withCheckedContinuation { continuation in
            writer.finish(warning: nil) { continuation.resume(returning: $0) }
        }
        let take = try result.get()
        XCTAssertEqual(stages, [.h264Create, .h264Start, .cafOpen, .firstAudioWrite, .videoStartSession, .firstVideoAppend])
        let timing = try Data(contentsOf: directory.appendingPathComponent("timing.json"))
        let metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: timing) as? [String: Any])
        let firstVideo = try XCTUnwrap(metadata["videoStartPTS"] as? Double)
        let firstAudio = try XCTUnwrap(metadata["audioStartPTS"] as? Double)
        let recorded = try XCTUnwrap(take.playback)
        XCTAssertGreaterThanOrEqual(firstVideo, 1.04)
        XCTAssertEqual(firstAudio, 1, accuracy: 1.0 / 48_000)
        XCTAssertEqual(take.audioOffsetSeconds, firstAudio - firstVideo, accuracy: 0.00001)
        XCTAssertEqual(recorded.backingOffsetSeconds, 1 - firstVideo, accuracy: 0.00001)
        XCTAssertEqual(try XCTUnwrap(recorded.scoreStartSeconds), firstVideo - 1, accuracy: 0.00001)
        XCTAssertEqual(recorded.backingSourceStartSeconds, 0.1)
        // The exported mix uses a backing pulse. The CAF must retain only the
        // constant signal supplied to the capture branch, including at the pulse.
        let dry = try AVAudioFile(forReading: directory.appendingPathComponent("guitar.caf"))
        XCTAssertEqual(dry.length, Int64(frames - 480))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: dry.processingFormat,
                                                   frameCapacity: AVAudioFrameCount(dry.length)))
        try dry.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertTrue((0..<Int(buffer.frameLength)).allSatisfy { abs(samples[$0] - 0.25) < 0.0001 })
    }

    func testAudioOnlyProducesRealAudioWithoutVideoAndKeepsDryPCMAndClickSeparate() async throws {
        try await verifyAudioOnlyTake(callbackFrames: 480)
    }

    func testAudioOnlyKeepsAllSamplesFromOneLargeCrossingBuffer() async throws {
        try await verifyAudioOnlyTake(callbackFrames: 36_240)
    }

    private func verifyAudioOnlyTake(callbackFrames: Int) async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backing = directory.appendingPathComponent("backing.wav")
        try writePulse(to: backing, sampleRate: 48_000, pulseStart: 0.20)
        let plan = RecordingPlaybackPlan(backingURL: backing, countInEnabled: true)
        let metadata = RecordedPlayback(backingFilename: "backing.wav", backingDisplayName: "Fixture",
                                       backingSourceStartSeconds: 0, backingOffsetSeconds: 0,
                                       countInBars: 1, bpm: 120, beatsPerBar: 4, beatUnit: 4)
        let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "fixture",
                                    isUSBInput: true, playback: metadata, mode: .audioOnly, metronomePlan: plan)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        try writer.prepare(audioFormat: format, videoDimensions: nil)
        writer.arm(at: CMTime(value: 1, timescale: 1))
        try writer.append(videoSample(milliseconds: 1040), isVideo: true)
        XCTAssertFalse(writer.hasSamples)
        // A varying, exactly representable signal exposes dropped, duplicated and misaligned frames.
        let expected: [Float] = (0..<36_000).map { frame in
            0.125 + Float((frame / 480 + frame % 31) % 128) / 512
        }
        let firstKept = callbackFrames - 240
        let crossing = Array(repeating: Float(0.8), count: 240) + Array(expected.prefix(firstKept))
        try writer.append(audioSample(firstFrame: 47_760, count: callbackFrames, values: crossing), isVideo: false)
        for start in stride(from: firstKept, to: expected.count, by: callbackFrames) {
            let values = Array(expected[start..<min(start + callbackFrames, expected.count)])
            try writer.append(audioSample(firstFrame: 48_000 + Int64(start), count: values.count, values: values), isVideo: false)
        }
        let result: Result<CapturedTake, Error> = await withCheckedContinuation { continuation in
            writer.finish(warning: nil) { continuation.resume(returning: $0) }
        }
        let take = try result.get()
        XCTAssertEqual(take.mode, .audioOnly)
        XCTAssertNil(take.videoURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("video.mov").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("recording.mp4").path))
        XCTAssertEqual(take.outputURL.lastPathComponent, "recording.m4a")
        let asset = AVURLAsset(url: take.outputURL)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(audioTracks.count, 1)
        XCTAssertTrue(videoTracks.isEmpty)
        XCTAssertEqual(take.duration, 0.75, accuracy: 0.002)
        let dry = try AVAudioFile(forReading: take.audioURL)
        XCTAssertEqual(dry.length, 36_000)
        let samples = try readFirstChannelToEnd(dry)
        XCTAssertEqual(samples.count, expected.count, "Decoded CAF frames; file declares \(dry.length)")
        if let index = (0..<min(samples.count, expected.count)).first(where: { abs(samples[$0] - expected[$0]) >= 0.00001 || !samples[$0].isFinite }) {
            XCTFail("First dry CAF mismatch at frame \(index) of \(samples.count): got \(samples[index]), expected \(expected[index]); format \(dry.fileFormat)")
        }
        let click = try AVAudioFile(forReading: directory.appendingPathComponent(try XCTUnwrap(take.playback?.metronomeFilename)))
        XCTAssertEqual(click.length, 36_000)
        let clicks = try readFirstChannelToEnd(click)
        guard clicks.count == expected.count else { return XCTFail("Decoded \(clicks.count) click frames; expected \(expected.count)") }
        XCTAssertTrue(clicks[0..<1000].contains { abs($0) > 0.2 })
        XCTAssertTrue(clicks[24000..<25000].contains { abs($0) > 0.1 })
        XCTAssertEqual(clicks[12_000], 0, accuracy: 0.00001)
        let timingData = try Data(contentsOf: directory.appendingPathComponent("timing.json"))
        let timing = try XCTUnwrap(JSONSerialization.jsonObject(with: timingData) as? [String: Any])
        XCTAssertNil(timing["videoStartPTS"])
        XCTAssertEqual(timing["mode"] as? String, "audioOnly")
        XCTAssertEqual(try XCTUnwrap(timing["audioStartPTS"] as? Double), 1, accuracy: 1.0 / 48_000)
    }

    private func readFirstChannelToEnd(_ file: AVAudioFile) throws -> [Float] {
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1024))
        var samples: [Float] = []
        while file.framePosition < file.length {
            try file.read(into: buffer, frameCount: buffer.frameCapacity)
            guard buffer.frameLength > 0 else { break }
            let channel = try XCTUnwrap(buffer.floatChannelData?[0])
            samples.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }
        return samples
    }

    func testCancellingPreparedWriterRemovesEmptyFilesAndAllowsRetry() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: true)
        try prepare(writer)
        writer.arm(at: CMTime(value: 48_000, timescale: 48_000))
        writer.stopAcceptingSamples()
        try writer.append(audioSample(firstFrame: 48_000, count: 480, values: Array(repeating: 0.25, count: 480)), isVideo: false)
        XCTAssertFalse(writer.hasSamples)
        try writer.discardUnusedFiles()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
        let retry = try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: true)
        try prepare(retry)
        try retry.discardUnusedFiles()
    }

    func testCancellingAudioOnlyCountInLeavesNoMediaOrClickFiles() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "fixture", isUSBInput: true,
                                    mode: .audioOnly, metronomePlan: RecordingPlaybackPlan())
        try writer.prepare(audioFormat: XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)), videoDimensions: nil)
        writer.arm(at: CMTime(value: 5, timescale: 1))
        try writer.append(audioSample(firstFrame: 0, count: 110, values: Array(repeating: 1, count: 110)), isVideo: false)
        writer.stopAcceptingSamples()
        try writer.discardUnusedFiles()
        XCTAssertFalse(writer.hasSamples)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    func testSavedScoreClickUsesItsActualTimingAndRate() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let source = directory.appendingPathComponent("score-click.wav")
        try writePulse(to: source, sampleRate: 44_100, pulseStart: 0.25)
        try RecordingMetronome.saveTrack(in: directory, seconds: 0.5, plan: RecordingPlaybackPlan(scoreClickURL: source),
                                        scoreClick: AVAudioFile(forReading: source))
        let saved = try AVAudioFile(forReading: directory.appendingPathComponent("metronome.caf"))
        XCTAssertEqual(saved.processingFormat.sampleRate, 44_100)
        XCTAssertEqual(saved.length, 22_050)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: saved.processingFormat, frameCapacity: 22_050))
        try saved.read(into: buffer)
        let samples = try XCTUnwrap(buffer.floatChannelData?[0])
        XCTAssertEqual(samples[100], 0, accuracy: 0.00001)
        XCTAssertEqual(samples[11_100], 0.2, accuracy: 0.00001)
    }

    func testPreparingRejectsOutputCreatedAfterInitializationAndPreservesItsContents() throws {
        for name in ["video.mov", "guitar.caf"] {
            let directory = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: directory) }
            let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: true)
            let marker = Data("existing media".utf8)
            let url = directory.appendingPathComponent(name)
            try marker.write(to: url)
            XCTAssertThrowsError(try prepare(writer))
            try writer.discardUnusedFiles()
            XCTAssertEqual(try Data(contentsOf: url), marker)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [name])
        }
    }

    func testUnexpectedPCMFormatAfterPreparationRejectsFirstSample() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let writer = try TakeWriter(directory: directory, inputName: "Test", inputUID: "test", isUSBInput: true)
        try prepare(writer, sampleRate: 44_100)
        writer.arm(at: .zero)
        let sample = try audioSample(firstFrame: 0, count: 220, values: Array(repeating: 0.25, count: 220))
        XCTAssertThrowsError(try writer.append(sample, isVideo: false))
        XCTAssertFalse(writer.hasSamples)
        try writer.discardUnusedFiles()
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
    }

    private func prepare(_ writer: TakeWriter, sampleRate: Double = 48_000) throws {
        try writer.prepare(audioFormat: XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)),
                           videoDimensions: CMVideoDimensions(width: 64, height: 48))
    }

    @MainActor
    func testCancelScheduledPlaybackStopsAllNodesAndNewTakeCanStart() throws {
        let audio = AVAudioSession.sharedInstance()
        let previous = (category: audio.category, mode: audio.mode, options: audio.categoryOptions)
        let first = RecordingPlaybackEngine()
        let second = RecordingPlaybackEngine()
        defer {
            first.stop()
            second.stop()
            try? audio.setActive(false)
            try? audio.setCategory(previous.category, mode: previous.mode, options: previous.options)
        }
        try audio.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        try audio.setActive(true)
        let inputs = audio.currentRoute.inputs.map(\.uid)
        let outputs = audio.currentRoute.outputs.map(\.uid)
        let plan = RecordingPlaybackPlan(countInEnabled: true, metronomeEnabled: true)
        try first.prepare(plan)
        XCTAssertEqual(first.countInDuration, 2, accuracy: 0.0001)
        let original = RecordingSchedule(plan: plan, countInDuration: first.countInDuration,
                                         nowHostTime: RecordingSchedule.currentHostTime)
        first.schedule(original)
        first.schedule(original)
        XCTAssertTrue(first.isPlaying)
        first.stop()
        first.schedule(original)
        XCTAssertFalse(first.isPlaying)
        XCTAssertFalse(first.isScheduled)
        var directStart = plan
        directStart.countInEnabled = false
        try second.prepare(directStart)
        XCTAssertEqual(second.countInDuration, 0)
        second.schedule(RecordingSchedule(plan: directStart, countInDuration: second.countInDuration,
                                          nowHostTime: RecordingSchedule.currentHostTime))
        XCTAssertTrue(second.isPlaying)
        XCTAssertEqual(audio.category, .playAndRecord)
        XCTAssertEqual(audio.mode, .measurement)
        XCTAssertEqual(audio.currentRoute.inputs.map(\.uid), inputs)
        XCTAssertEqual(audio.currentRoute.outputs.map(\.uid), outputs)
    }

    func testBackingOffsetAndScoreMixAtSharedHostTime() async throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let backing = directory.appendingPathComponent("backing.wav")
        let score = directory.appendingPathComponent("score.wav")
        try writePulse(to: backing, sampleRate: 44_100, pulseStart: 0.35)
        try writePulse(to: score, sampleRate: 48_000, pulseStart: 0)

        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        let engine = AVAudioEngine()
        let transport = RecordingPlaybackEngine(engine: engine)
        defer {
            transport.stop()
            try? session.setActive(false)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        try session.setActive(true)
        var plan = RecordingPlaybackPlan(backingURL: backing, scoreAudioURL: score,
            scoreClickURL: score, backingSourceStartSeconds: 0.35, bpm: 240, beatsPerBar: 1, countInEnabled: true)
        plan.scoreAudioEnabled = true
        plan.scoreVolume = 1
        plan.backingVolume = 1
        plan.clickVolume = 0
        try transport.prepare(plan)
        let schedule = RecordingSchedule(plan: plan, countInDuration: transport.countInDuration,
                                         nowHostTime: RecordingSchedule.currentHostTime)
        let mixed = expectation(description: "Backing and score overlap on their first pulse")
        var didHearMix = false
        let mixer = engine.mainMixerNode
        mixer.installTap(onBus: 0, bufferSize: 512, format: nil) { buffer, time in
            guard !didHearMix, time.isHostTimeValid, let channel = buffer.floatChannelData?[0] else { return }
            // Each stem peaks at 0.2. Only the overlapping pulses can cross the threshold.
            let sinceStart = schedule.elapsed(at: time.hostTime)
            for frame in 0..<Int(buffer.frameLength) where channel[frame] > 0.25 {
                let offset = sinceStart + Double(frame) / buffer.format.sampleRate
                XCTAssertLessThan(abs(offset), 0.10, "Mixed stems did not begin at the common start")
                didHearMix = true
                mixed.fulfill()
                break
            }
        }
        defer { mixer.removeTap(onBus: 0) }
        transport.schedule(schedule)
        await fulfillment(of: [mixed], timeout: 5)
    }

    private func writePulse(to url: URL, sampleRate: Double, pulseStart: Double) throws {
        let disk = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate, channels: 2, interleaved: true))
        let file = try AVAudioFile(forWriting: url, settings: disk.settings)
        let frames = Int(sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                                    frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = buffer.frameCapacity
        let channels = try XCTUnwrap(buffer.floatChannelData)
        let start = Int((pulseStart * sampleRate).rounded())
        for channel in 0..<2 {
            channels[channel].initialize(repeating: 0, count: frames)
            channels[channel].advanced(by: start).update(repeating: 0.2, count: Int(sampleRate * 0.05))
        }
        try file.write(from: buffer)
    }

    func testInvalidSettingsCannotArmPlayback() {
        for plan in [RecordingPlaybackPlan(bpm: .nan), RecordingPlaybackPlan(beatUnit: 3),
                     RecordingPlaybackPlan(backingVolume: 2.1), RecordingPlaybackPlan(clickVolume: .infinity)] {
            XCTAssertThrowsError(try plan.validate())
        }
    }

    private func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func videoSample(milliseconds: Int) throws -> CMSampleBuffer {
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &image), kCVReturnSuccess)
        let pixel = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(pixel, [])
        if let base = CVPixelBufferGetBaseAddress(pixel) {
            memset(base, 0, CVPixelBufferGetBytesPerRow(pixel) * CVPixelBufferGetHeight(pixel))
        }
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var format: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault,
            imageBuffer: pixel, formatDescriptionOut: &format), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 40, timescale: 1_000),
            presentationTimeStamp: CMTime(value: Int64(milliseconds), timescale: 1_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel,
            formatDescription: try XCTUnwrap(format), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }

    private func audioSample(firstFrame: Int64, count: Int, values: [Float]) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        var description: CMAudioFormatDescription?
        XCTAssertEqual(CMAudioFormatDescriptionCreate(allocator: kCFAllocatorDefault, asbd: format.streamDescription,
            layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil, extensions: nil,
            formatDescriptionOut: &description), noErr)
        var block: CMBlockBuffer?
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: count * MemoryLayout<Float>.size, blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil, offsetToData: 0, dataLength: count * MemoryLayout<Float>.size,
            flags: 0, blockBufferOut: &block), kCMBlockBufferNoErr)
        let bytes = try XCTUnwrap(block)
        values.withUnsafeBytes { data in
            XCTAssertEqual(CMBlockBufferReplaceDataBytes(with: data.baseAddress!, blockBuffer: bytes,
                offsetIntoDestination: 0, dataLength: data.count), kCMBlockBufferNoErr)
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000),
                                       presentationTimeStamp: CMTime(value: firstFrame, timescale: 48_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: bytes,
            formatDescription: description, sampleCount: count, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil,
            sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }
}
