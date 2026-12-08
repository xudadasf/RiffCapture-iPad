import AVFoundation
import XCTest
@testable import RiffCapture

final class AudioDiagnosticsTests: XCTestCase {
    func testShareableSnapshotAllowsOnlyKnownEventsAndTypedDeviceInformation() {
        let secretName = "Private Device Name"
        let secretID = "Private-USB-UID-12345678"
        let secretFile = "/Users/private/My Secret Song.gp"
        let state = """
        currentInputs=[{name=USB Audio CODEC, type=\(AVAudioSession.Port.headsetMic.rawValue), uid=\(secretID), channels=[1:\(secretName)]}]
        currentOutputs=[{name=\(secretName), type=\(AVAudioSession.Port.headphones.rawValue), uid=\(secretID), channels=[]}]
        """
        let log = AudioDiagnostics(fileURL: nil, snapshot: { state })
        log.record("capture.prepare generation=123 source=usb mode=audioOnly")
        log.record("monitor.frames scheduled=440 dropped=110 underrun=220")
        log.record("unknown.\(secretID) filename=\(secretFile)")
        let failure = NSError(domain: secretName, code: -50, userInfo: [NSLocalizedDescriptionKey: secretFile])
        log.record("capture.prepareFailed 未检测到 USB \(secretFile)", error: failure)
        let snapshot = log.reportSnapshot(page: .recording, phase: .failed, source: .usb, mode: .audioOnly, monitor: .software)
        for wanted in ["版本", "iPadOS", "时间", "入口　录制", "失败 · USB 输入 · 纯音频 · 监听 软件返听",
                       "无 USB 输入", "USB（有线麦克风） → 有线耳机", "错误码 -50", "丢帧 110", "欠载帧 220"] {
            XCTAssertTrue(snapshot.contains(wanted), wanted)
        }
        for unwanted in [secretName, secretID, secretFile, "channels=[", "uid=", "unknown.", "launch="] {
            XCTAssertFalse(snapshot.contains(unwanted), unwanted)
        }
        log.record("editor.export.failed", error: failure)
        let symptom = "导入示例.gp 后弹窗\n6/8 拍，第 00:12.5 秒"
        let frozen = AudioDiagnostics.shareableReport(snapshot: snapshot, symptom: " \n" + symptom + " \n")
        XCTAssertTrue(frozen.hasSuffix(symptom))
        XCTAssertFalse(frozen.contains("编辑导出失败"))
        XCTAssertTrue(log.reportSnapshot(page: .editor).contains("编辑导出失败"))
        XCTAssertTrue(AudioDiagnostics.shareableReport(snapshot: snapshot, symptom: "  ").hasSuffix("未填写"))
        let limit = String(repeating: "谱", count: 1000)
        XCTAssertTrue(AudioDiagnostics.shareableReport(snapshot: snapshot, symptom: limit + "溢出").hasSuffix(limit))
    }

    func testShareableHistoryRestoresRecentRelevantFailureAndLimitsNoise() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("events.json")
        let log = AudioDiagnostics(fileURL: file, snapshot: { "currentInputs=[]\ncurrentOutputs=[]" })
        log.record("editor.export.failed", error: NSError(domain: "private", code: 17))
        for _ in 0..<12 { log.record("capture.routeChanged") }
        _ = log.report() // Flush persisted events before simulating a relaunch.
        let restored = AudioDiagnostics(fileURL: file, snapshot: { "" }).reportSnapshot(page: .editor)
        XCTAssertTrue(restored.contains("（先前运行）编辑导出失败"))
        XCTAssertEqual(restored.components(separatedBy: "音频路由改变").count - 1, 6)
        XCTAssertFalse(restored.contains("private"))
    }

    func testEventKeepsCallTimeSnapshotAndPersistsAcrossInstances() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("recent.json")
        var state = "route=USB category=playAndRecord"
        let log = AudioDiagnostics(fileURL: file, snapshot: { state })
        log.record("activation failed", error: NSError(domain: "AVAudioSession", code: -50,
            userInfo: [NSLocalizedDescriptionKey: "fixture failure"]))
        state = "route=builtIn category=playback"
        let report = log.report() // Wait for pending writes.
        XCTAssertTrue(report.contains("当前会话（只读快照）\nroute=builtIn"))
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries[0]["state"] as? String, "route=USB category=playAndRecord")
        XCTAssertTrue((entries[0]["error"] as? String ?? "").contains("code=-50"))
        XCTAssertNotNil(entries[0]["timestamp"] as? String)
        XCTAssertGreaterThan(entries[0]["uptime"] as? Double ?? 0, 0)
        let restored = AudioDiagnostics(fileURL: file, snapshot: { "new launch" }).report()
        XCTAssertTrue(restored.contains("activation failed"))
        XCTAssertTrue(restored.contains("fixture failure"))
        XCTAssertTrue(restored.contains("route=USB"))
    }

    func testConcurrentWritersProduceBoundedDecodableHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("recent.json")
        let log = AudioDiagnostics(fileURL: file, maximumEntries: 12, snapshot: { "fixture" })
        DispatchQueue.concurrentPerform(iterations: 60) { log.record("event-\($0)") }
        _ = log.report()
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertEqual(entries.count, 12)
        XCTAssertEqual(Set(entries.compactMap { $0["event"] as? String }).count, 12)
        log.record("final")
        _ = log.report()
        let restored = AudioDiagnostics(fileURL: file, maximumEntries: 12, snapshot: { "fixture" }).report()
        XCTAssertTrue(restored.contains("事件：final"))
    }

    func testCorruptHistoryDoesNotPreventNewDiagnosticsAndLongEventsAreBounded() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("recent.json")
        try Data("invalid json".utf8).write(to: file)
        let log = AudioDiagnostics(fileURL: file, maximumEntries: 2, snapshot: { "fixture" })
        XCTAssertTrue(log.report().contains("读取历史日志失败"))
        log.record(String(repeating: "X", count: 20_000))
        _ = log.report()
        let bounded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        XCTAssertEqual((bounded.first?["event"] as? String)?.count, 2048)
        log.record("retained")
        log.record("latest")
        let report = log.report()
        XCTAssertFalse(report.contains("读取历史日志失败"))
        XCTAssertFalse(report.contains(String(repeating: "X", count: 50)))
        XCTAssertTrue(report.contains("事件：retained"))
        XCTAssertTrue(report.contains("事件：latest"))
        XCTAssertLessThan(try Data(contentsOf: file).count, 10_000)
    }
}

final class AudioInputStatsTests: XCTestCase {
    func testSilentPCMIsValidInputAndReportsFreshCallback() throws {
        var stats = AudioInputStats()
        XCTAssertEqual(stats.lastHostTime, 0)
        stats.record(try pcm(value: 0, interleaved: true))
        XCTAssertEqual(stats.callbacks, 1)
        XCTAssertEqual(stats.frames, 128)
        XCTAssertGreaterThan(stats.lastHostTime, 0)
        XCTAssertTrue(stats.description.contains("48000 Hz"))
        XCTAssertTrue(stats.description.contains("抽样为静音"))
        XCTAssertTrue(stats.description.contains("最后有效 PCM"))
    }

    func testIntegerInterleavedAndPlanarFloatReportActualSignalEnergy() throws {
        for interleaved in [true, false] {
            var stats = AudioInputStats()
            stats.record(try pcm(value: 0.5, interleaved: interleaved))
            XCTAssertEqual(stats.frames, 128)
            XCTAssertTrue(stats.description.contains("峰值 -6.0 dBFS"), stats.description)
            XCTAssertTrue(stats.description.contains("RMS -6.0 dBFS"), stats.description)
        }
    }

    func testInvalidCallbackDoesNotCreateValidFramesOrAdvanceValidSampleTime() throws {
        var stats = AudioInputStats()
        let invalid = try pcm(value: 0, interleaved: true)
        CMSampleBufferInvalidate(invalid)
        stats.record(invalid)
        XCTAssertEqual(stats.callbacks, 1)
        XCTAssertEqual(stats.frames, 0)
        XCTAssertEqual(stats.lastHostTime, 0)
        stats.record(try pcm(value: 0, interleaved: true))
        let validTime = stats.lastHostTime
        stats.record(invalid)
        XCTAssertEqual(stats.callbacks, 3)
        XCTAssertEqual(stats.frames, 128)
        XCTAssertEqual(stats.lastHostTime, validTime)
        XCTAssertTrue(stats.description.contains("无效回调 2 次"))
    }

    func testUSBMeterKeepsStereoChannelsIndependentInBothPCMLayouts() throws {
        for interleaved in [true, false] {
            var meter = USBInputMeterAnalyzer()
            let sample = try pcm(value: -0.5, interleaved: interleaved, right: 0.125)
            let reading = try XCTUnwrap(measure(sample, with: &meter, at: 1))
            XCTAssertEqual(reading.leftDB, -6.02, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(reading.rightDB), -18.06, accuracy: 0.01)
            XCTAssertEqual(reading.leftPeakDB, reading.leftDB, accuracy: 0.01)
            XCTAssertEqual(try XCTUnwrap(reading.rightPeakDB), -18.06, accuracy: 0.01)
        }
    }

    func testUSBMeterAccumulatesBriefTransientBetweenUpdatesThenHoldsAndDecays() throws {
        var meter = USBInputMeterAnalyzer()
        let silent = try pcm(value: 0, interleaved: true, channels: 1)
        let pluck = try pcm(value: -1, interleaved: true, channels: 1, impulseFrame: 125)
        let initial = try XCTUnwrap(measure(silent, with: &meter, at: 1))
        XCTAssertLessThanOrEqual(initial.leftDB, -60)
        XCTAssertNil(initial.rightDB)
        XCTAssertNil(initial.rightPeakDB)
        XCTAssertNil(try measure(pluck, with: &meter, at: 1.01))
        let hit = try XCTUnwrap(measure(silent, with: &meter, at: 1.07))
        XCTAssertEqual(hit.leftPeakDB, 0, accuracy: 0.001)
        // One full-scale sample in a window containing 256 PCM frames.
        XCTAssertEqual(hit.leftDB, -24.08, accuracy: 0.01)
        let held = try XCTUnwrap(measure(silent, with: &meter, at: 1.8))
        XCTAssertLessThanOrEqual(held.leftDB, -60)
        XCTAssertEqual(held.leftPeakDB, 0, accuracy: 0.001)
        let decayed = try XCTUnwrap(measure(silent, with: &meter, at: 2.12))
        XCTAssertEqual(decayed.leftPeakDB, -6, accuracy: 0.01)
    }

    private func measure(_ sample: CMSampleBuffer, with meter: inout USBInputMeterAnalyzer, at time: Double) throws -> USBInputMeterReading? {
        let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        let stream = try XCTUnwrap(CMAudioFormatDescriptionGetStreamBasicDescription(description))
        return meter.measure(sample, format: try XCTUnwrap(AVAudioFormat(streamDescription: stream)), at: time)
    }

    private func pcm(value: Float, interleaved: Bool, channels: AVAudioChannelCount = 2,
                     right: Float? = nil, impulseFrame: Int? = nil) throws -> CMSampleBuffer {
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: interleaved ? .pcmFormatInt16 : .pcmFormatFloat32,
                                               sampleRate: 48_000, channels: channels, interleaved: interleaved))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128))
        buffer.frameLength = 128
        for channel in 0..<Int(channels) {
            for frame in 0..<128 {
                let amplitude = (impulseFrame == nil || impulseFrame == frame) ? (channel == 0 ? value : right ?? value) : 0
                if interleaved { buffer.int16ChannelData![0][frame * Int(channels) + channel] = Int16(amplitude * 32768) }
                else { buffer.floatChannelData![channel][frame] = amplitude }
            }
        }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48_000), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: nil,
            formatDescription: format.formatDescription, sampleCount: 128, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample), noErr)
        let result = try XCTUnwrap(sample)
        XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(result, blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault, flags: 0, bufferList: buffer.audioBufferList), noErr)
        return result
    }
}
