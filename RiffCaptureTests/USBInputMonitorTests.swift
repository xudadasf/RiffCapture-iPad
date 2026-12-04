import AVFoundation
import XCTest
@testable import RiffCapture

final class USBInputMonitorTests: XCTestCase {
    func testSoftwareReturnRequiresUSBInputAndOnlyWiredListeningOutputs() {
        XCTAssertTrue(USBInputMonitor.allows(input: .headsetMic, inputName: "USB Audio CODEC", outputs: [.headphones]))
        XCTAssertFalse(USBInputMonitor.allows(input: .headsetMic, inputName: "Headset Microphone", outputs: [.headphones]))
        XCTAssertFalse(USBInputMonitor.allows(input: .headsetMic, inputName: "USB Audio CODEC", outputs: [.builtInSpeaker]))
        XCTAssertTrue(USBInputMonitor.allows(input: .usbAudio, outputs: [.usbAudio]))
        XCTAssertTrue(USBInputMonitor.allows(input: .usbAudio, outputs: [.headphones]))
        XCTAssertFalse(USBInputMonitor.allows(input: .builtInMic, outputs: [.headphones]))
        XCTAssertFalse(USBInputMonitor.allows(input: nil, outputs: [.usbAudio]))
        let unsafe: [[AVAudioSession.Port]] = [[], [.builtInSpeaker], [.usbAudio, .builtInSpeaker], [.bluetoothA2DP], [.airPlay]]
        for outputs in unsafe {
            XCTAssertFalse(USBInputMonitor.allows(input: .usbAudio, outputs: outputs))
        }
    }

    func testMonitorRendersCapturedStereoWithIndependentGainAndLeavesInputPCMIntact() throws {
        for rate in [44_100.0, 48_000.0] {
            let engine = AVAudioEngine()
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            let transport = RecordingPlaybackEngine(engine: engine)
            XCTAssertNil(transport.monitor)
            let stream = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 0.5)
            defer { transport.stopMonitoring(); transport.stop() }
            let sample = try stereoPCM(rate: rate)
            let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
            func checkReturn(gain: Float) throws {
                stream.node.volume = gain
                try stream.append(sample)
                var matchingFrames = 0
                for _ in 0..<3 {
                    XCTAssertEqual(try engine.renderOffline(512, to: rendered), .success)
                    let output = try XCTUnwrap(rendered.floatChannelData)
                    for i in 0..<Int(rendered.frameLength)
                        where abs(output[0][i] - 0.25 * gain) < 0.01 && abs(output[1][i] + 0.5 * gain) < 0.01 {
                        matchingFrames += 1
                    }
                }
                XCTAssertGreaterThan(matchingFrames, 256, "Both stereo channels must render within the first 1536 frames")
            }
            try checkReturn(gain: 0.5)
            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var raw = [Int16](repeating: 0, count: 2)
            let status = raw.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            XCTAssertEqual(raw, [8192, -16384])
            // Count-in and click players attach to the same running mixer. Ending a take keeps the preview return alive.
            try transport.prepare(RecordingPlaybackPlan(countInEnabled: true, metronomeEnabled: true))
            XCTAssertTrue(transport.monitor === stream)
            transport.stop()
            XCTAssertTrue(engine.isRunning)
            XCTAssertTrue(engine.attachedNodes.contains(stream.node))
            try checkReturn(gain: 0.25)
            transport.stopMonitoring()
            XCTAssertNil(transport.monitor)
            XCTAssertFalse(engine.isRunning)
        }
    }

    func testShortStereoBlocksRenderInOrderAndRetainTheirActualLengthsWhenReused() throws {
        for quantum: AVAudioFrameCount in [128, 256] { try checkShortBlocks(renderQuantum: quantum) }
    }

    private func checkShortBlocks(renderQuantum: AVAudioFrameCount) throws {
        let rate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: renderQuantum)
        let transport = RecordingPlaybackEngine(engine: engine)
        let monitor = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 1)
        defer { transport.stopMonitoring() }
        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: renderQuantum))
        // Rendering before the first capture callback is expected at startup.
        XCTAssertEqual(try engine.renderOffline(renderQuantum, to: rendered), .success)
        XCTAssertEqual(monitor.underrunFrames, 0)
        for (firstLength, secondLength) in [(221, 221), (220, 220)] {
            let engineBefore = engine.manualRenderingSampleTime
            try monitor.append(stereoPCM(rate: rate, frames: firstLength))
            try monitor.append(stereoPCM(rate: rate, right: 16384, frames: secondLength, left: -8192))
            var left: [Float] = [], right: [Float] = []
            for _ in 0..<(2048 / Int(renderQuantum)) {
                XCTAssertEqual(try engine.renderOffline(renderQuantum, to: rendered), .success)
                let channels = try XCTUnwrap(rendered.floatChannelData)
                left.append(contentsOf: UnsafeBufferPointer(start: channels[0], count: Int(rendered.frameLength)))
                right.append(contentsOf: UnsafeBufferPointer(start: channels[1], count: Int(rendered.frameLength)))
            }
            let start = try XCTUnwrap(left.firstIndex(where: { $0 > 0.001 }))
            let change = try XCTUnwrap(left.firstIndex(where: { $0 < -0.001 }))
            let end = try XCTUnwrap(left.lastIndex(where: { $0 < -0.001 }))
            let context = "quantum=\(renderQuantum), lengths=\(firstLength)/\(secondLength), start/change/end=\(start)/\(change)/\(end), engine before/after=\(engineBefore)/\(engine.manualRenderingSampleTime), scheduled/dropped=\(monitor.scheduledFrames)/\(monitor.droppedFrames)"
            XCTAssertLessThan(start, Int(renderQuantum), "First block must sound in the first render cycle, including after idle. \(context)")
            XCTAssertEqual(change - start, firstLength, context)
            XCTAssertEqual(end - change + 1, secondLength, context)
            XCTAssertEqual(left.filter { $0 > 0.001 }.count, firstLength)
            XCTAssertEqual(left.filter { $0 < -0.001 }.count, secondLength)
            XCTAssertTrue(zip(left, right).allSatisfy { pair in abs(2 * pair.0 + pair.1) < 0.02 })
        }
        XCTAssertEqual(monitor.scheduledFrames, 882)
        XCTAssertEqual(monitor.droppedFrames, 0)
        XCTAssertGreaterThan(monitor.underrunFrames, 0, "The deliberate idle interval after each pair must be reported.")
    }

    func testSaturationCountsWholeBlocksAndReopeningStartsWithAvailableBuffers() throws {
        let rate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        let transport = RecordingPlaybackEngine(engine: engine)
        let sample = try stereoPCM(rate: rate, frames: 220)
        for _ in 0..<2 {
            let monitor = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 1)
            XCTAssertEqual(monitor.droppedFrames, 0)
            // Without rendering, both buffers stay in flight. The third callback must never block the recorder.
            for _ in 0..<3 { try monitor.append(sample) }
            XCTAssertEqual(monitor.scheduledFrames, 440)
            XCTAssertEqual(monitor.droppedFrames, 220)
            transport.stopMonitoring()
        }
    }

    func testFourBunchedUCA222CallbacksFitAndTheFifthIsDroppedWhole() throws {
        let rate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 128)
        let transport = RecordingPlaybackEngine(engine: engine)
        let monitor = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 1)
        defer { transport.stopMonitoring() }
        for block in 1...4 {
            let amplitude = Int16(block * 4096)
            try monitor.append(stereoPCM(rate: rate, right: -amplitude, frames: 110, left: amplitude))
        }
        XCTAssertEqual(monitor.scheduledFrames, 440)
        XCTAssertEqual(monitor.droppedFrames, 0)
        try monitor.append(stereoPCM(rate: rate, frames: 110))
        XCTAssertEqual(monitor.scheduledFrames, 440)
        XCTAssertEqual(monitor.droppedFrames, 110)

        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        var offset = 0
        while offset < 440 {
            let count = min(128, 440 - offset)
            XCTAssertEqual(try engine.renderOffline(AVAudioFrameCount(count), to: rendered), .success)
            let channels = try XCTUnwrap(rendered.floatChannelData)
            for i in 0..<count {
                let expected = Float((offset + i) / 110 + 1) / 8
                guard abs(channels[0][i] - expected) < 0.001, abs(channels[1][i] + expected) < 0.001 else {
                    XCTFail("Incorrect stereo sample at frame \(offset + i)")
                    return
                }
            }
            offset += count
        }
        XCTAssertEqual(monitor.underrunFrames, 0)
    }

    func testContinuousStereoReturnAcrossRingWrap() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 256)
        let transport = RecordingPlaybackEngine(engine: engine)
        let monitor = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 1)
        defer { transport.stopMonitoring() }
        let first = try stereoPCM(rate: 44_100, frames: 128)
        let second = try stereoPCM(rate: 44_100, right: 16384, frames: 128, left: -8192)
        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 256))
        for _ in 0..<180 {
            try monitor.append(first)
            try monitor.append(second)
            XCTAssertEqual(try engine.renderOffline(256, to: rendered), .success)
            let channels = try XCTUnwrap(rendered.floatChannelData)
            for i in 0..<256 {
                let expected: Float = i < 128 ? 0.25 : -0.25
                guard abs(channels[0][i] - expected) < 0.01,
                      abs(channels[1][i] + 2 * expected) < 0.01 else {
                    XCTFail("Stereo discontinuity at frame \(engine.manualRenderingSampleTime - 256 + Int64(i))")
                    return
                }
            }
        }
        XCTAssertEqual(monitor.scheduledFrames, 46_080)
        XCTAssertEqual(monitor.droppedFrames, 0)
        XCTAssertEqual(monitor.underrunFrames, 0)
    }

    func testLiveCueFadersIndependentlyReachDoubleUnityAndRespectMetronomeMute() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        func stem(_ name: String, left: Float, right: Float) throws -> URL {
            let url = directory.appendingPathComponent(name)
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
            pcm.frameLength = pcm.frameCapacity
            let channels = try XCTUnwrap(pcm.floatChannelData)
            channels[0].initialize(repeating: left, count: 48_000)
            channels[1].initialize(repeating: right, count: 48_000)
            try file.write(from: pcm)
            return url
        }
        let backing = try stem("backing.caf", left: 0.1, right: 0)
        let click = try stem("click.caf", left: 0, right: 0.125)
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
        let transport = RecordingPlaybackEngine(engine: engine)
        defer { transport.stop() }
        try transport.prepare(RecordingPlaybackPlan(backingURL: backing, scoreClickURL: click,
            countInEnabled: false, metronomeEnabled: true, backingVolume: 1, clickVolume: 1))
        for case let player as AVAudioPlayerNode in engine.attachedNodes { player.play() }
        let output = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 512))
        func check(_ left: Float, _ right: Float) throws {
            // Mixer parameter changes ramp over a render quantum.
            for _ in 0..<4 { XCTAssertEqual(try engine.renderOffline(512, to: output), .success) }
            let channels = try XCTUnwrap(output.floatChannelData)
            XCTAssertEqual(channels[0][500], left, accuracy: 0.002)
            XCTAssertEqual(channels[1][500], right, accuracy: 0.002)
        }
        try check(0.1, 0.125)
        transport.setMonitorMix(backing: 2, click: 0.5)
        try check(0.2, 0.0625)
        transport.setMonitorMix(backing: 0.25, click: 2)
        try check(0.025, 0.25)
        transport.setEnabled(metronome: false, scoreAudio: false)
        transport.setMonitorMix(backing: 1, click: 2)
        try check(0.1, 0)
    }

    func testSwitchToHardwareMonitoringKeepsOnlyBackingInTheMixerAndContinuesCapturingDryUSB() throws {
        let rate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let backing = directory.appendingPathComponent("backing.caf")
        func backingLeft(_ frame: Int) -> Float { (frame / 37).isMultiple(of: 2) ? 0.0625 : -0.0625 }
        do {
            let file = try AVAudioFile(forWriting: backing, settings: format.settings)
            let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
            audio.frameLength = audio.frameCapacity
            let data = try XCTUnwrap(audio.floatChannelData)
            for i in 0..<1024 {
                data[0][i] = backingLeft(i)
                data[1][i] = -backingLeft(i)
            }
            try file.write(from: audio)
        }
        let engine = AVAudioEngine()
        try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 128)
        let transport = RecordingPlaybackEngine(engine: engine)
        defer { transport.stopMonitoring(); transport.stop() }
        let stream = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 0.5)
        try transport.prepare(RecordingPlaybackPlan(backingURL: backing, countInEnabled: false, backingVolume: 1))
        // The offline engine uses sample time. Start the prepared transport players at its zero point.
        for case let player as AVAudioPlayerNode in engine.attachedNodes { player.play() }
        let rendered = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        func checkMix(at offset: Int, returnEnabled: Bool) throws {
            XCTAssertEqual(try engine.renderOffline(128, to: rendered), .success)
            let data = try XCTUnwrap(rendered.floatChannelData)
            for i in 0..<128 {
                let backing = backingLeft(offset + i)
                let left = backing + (returnEnabled ? 0.125 : 0)
                let right = -backing + (returnEnabled ? -0.25 : 0)
                guard abs(data[0][i] - left) < 0.001, abs(data[1][i] - right) < 0.001 else {
                    XCTFail("Unexpected mix at frame \(offset + i): \(data[0][i]), \(data[1][i]); expected \(left), \(right)")
                    return
                }
            }
        }
        let take = directory.appendingPathComponent("take")
        do {
            let writer = try TakeWriter(directory: take, inputName: "USB fixture", inputUID: "fixture", isUSBInput: true)
            let before = try stereoPCM(rate: rate, frames: 384)
            try writer.append(before, isVideo: false)
            try stream.append(before)
            try checkMix(at: 0, returnEnabled: true)
            // 256 dry frames are still queued when CaptureService's hardware-monitor path detaches the source.
            transport.stopMonitoring()
            XCTAssertNil(transport.monitor)
            let after = try stereoPCM(rate: rate, right: -8192, frames: 256, left: 16384, firstFrame: 384)
            try writer.append(after, isVideo: false)
            var meter = USBInputMeterAnalyzer()
            let pcm = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 2, interleaved: true))
            let level = try XCTUnwrap(meter.measure(after, format: pcm, at: 1))
            XCTAssertEqual(level.leftDB, -6.02, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(level.rightDB), -12.04, accuracy: 0.01)
            try checkMix(at: 128, returnEnabled: false)
            try checkMix(at: 256, returnEnabled: false)
        }
        let raw = try AVAudioFile(forReading: take.appendingPathComponent("guitar.caf"))
        XCTAssertEqual(raw.length, 640)
        let audio = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: raw.processingFormat, frameCapacity: 640))
        try raw.read(into: audio)
        let data = try XCTUnwrap(audio.floatChannelData)
        for i in 0..<640 {
            let left: Float = i < 384 ? 0.25 : 0.5
            let right: Float = i < 384 ? -0.5 : -0.25
            guard abs(data[0][i] - left) < 0.0001, abs(data[1][i] - right) < 0.0001 else {
                XCTFail("Dry USB recording changed at frame \(i)")
                return
            }
        }
    }

    func testLiveUSBAndScheduledBackingAreAudibleInTheSameMixerSamples() async throws {
        let rate = 48_000.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: rate, channels: 2))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let tone = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000))
            tone.frameLength = tone.frameCapacity
            let channels = try XCTUnwrap(tone.floatChannelData)
            for i in 0..<Int(tone.frameLength) {
                let value = Float(0.16 * sin(2 * .pi * 750 * Double(i) / rate))
                channels[0][i] = value
                channels[1][i] = value
            }
            try file.write(from: tone)
        }

        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        let engine = AVAudioEngine()
        let transport = RecordingPlaybackEngine(engine: engine)
        defer {
            transport.stopMonitoring()
            transport.stop()
            try? session.setActive(false)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
        try session.setCategory(.playAndRecord, mode: .measurement, options: [.defaultToSpeaker])
        try session.setActive(true)
        let monitor = try transport.startMonitoring(inputUID: "fixture", format: format, gain: 0.5)
        let guitar = try stereoPCM(rate: rate, right: 8192)
        try monitor.append(guitar)
        let plan = RecordingPlaybackPlan(backingURL: url, countInEnabled: false, backingVolume: 1)
        try transport.prepare(plan)
        let schedule = RecordingSchedule(plan: plan, countInDuration: 0, nowHostTime: RecordingSchedule.currentHostTime)
        let heard = expectation(description: "The same samples contain the live guitar offset and the 750 Hz backing tone")
        var detected = false
        engine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { buffer, time in
            guard !detected, time.isHostTimeValid, (0.03...0.85).contains(schedule.elapsed(at: time.hostTime)),
                  let channel = buffer.floatChannelData?[0], buffer.frameLength >= 256 else { return }
            let count = Int(buffer.frameLength)
            var sum = 0.0, sine = 0.0, cosine = 0.0
            for i in 0..<count {
                let value = Double(channel[i])
                let angle = 2 * Double.pi * 750 * Double(i) / buffer.format.sampleRate
                sum += value
                sine += value * sin(angle)
                cosine += value * cos(angle)
            }
            let guitarLevel = sum / Double(count)
            let backingAmplitude = 2 * hypot(sine, cosine) / Double(count)
            if abs(guitarLevel - 0.125) < 0.025 && abs(backingAmplitude - 0.16) < 0.025 {
                detected = true
                heard.fulfill()
            }
        }
        defer { engine.mainMixerNode.removeTap(onBus: 0) }
        transport.schedule(schedule)
        let feed = Task {
            for _ in 0..<100 {
                try Task.checkCancellation()
                try monitor.append(guitar)
                try await Task.sleep(for: .milliseconds(20))
            }
        }
        await fulfillment(of: [heard], timeout: 3)
        feed.cancel()
        do { try await feed.value } catch is CancellationError {}
    }

    private func stereoPCM(rate: Double, right: Int16 = -16384, frames: Int = 1024,
                           left: Int16 = 8192, firstFrame: Int64 = 0) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16,
                                                sampleRate: rate, channels: 2, interleaved: true))
        let values = Array(repeating: [left, right], count: frames).flatMap { $0 }
        var block: CMBlockBuffer?
        let byteCount = values.count * MemoryLayout<Int16>.size
        XCTAssertEqual(CMBlockBufferCreateWithMemoryBlock(allocator: kCFAllocatorDefault, memoryBlock: nil,
            blockLength: byteCount, blockAllocator: kCFAllocatorDefault, customBlockSource: nil,
            offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &block), noErr)
        let data = try XCTUnwrap(block)
        XCTAssertEqual(values.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: data, offsetIntoDestination: 0, dataLength: $0.count)
        }, noErr)
        var time = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: CMTimeScale(rate)),
                                      presentationTimeStamp: CMTime(value: firstFrame, timescale: CMTimeScale(rate)),
                                      decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: data,
            formatDescription: format.formatDescription, sampleCount: frames, sampleTimingEntryCount: 1,
            sampleTimingArray: &time, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }
}
