import Foundation

/// Only the capture sample queue mutates a live trace. No audio or device identifiers are retained.
final class CaptureStartupTrace {
    enum Stage: String {
        case outputPrepare, outputPrepareSettled, h264Create, h264Start, videoStartSession
        case firstVideoAppend, cafOpen, firstAudioWrite, settled, stopped
    }
    enum Edge: String { case begin, end, point }

    private struct Point {
        let stage: Stage
        let edge: Edge
        var operationTime: Double
        let sampleTime: Double
        let scheduled: Int
        let dropped: Int
        let underrun: UInt64?
        let pcmFrames: Int
        let maxCallbackGap: Double
        let maxPTSGap: Double
        let lastCallbackAge: Double?
    }

    private let number: Int
    private var points: [Point] = []
    private var lastAudioTime: Double?
    private var expectedAudioPTS: Double?
    private var maxCallbackGap = 0.0
    private var maxPTSGap = 0.0
    private var firstAudioComplete = false
    private var firstVideoComplete = false
    private static let loggingQueue = DispatchQueue(label: "RiffCapture.startup-diagnostics", qos: .utility)

    init(number: Int, lastAudioTime: Double?, mode: RecordingMode = .video) {
        self.number = number
        firstVideoComplete = mode == .audioOnly
        self.lastAudioTime = lastAudioTime
        points.reserveCapacity(18)
    }

    func audioArrived(at time: Double, pts: Double, frames: Int, rate: Double) {
        if let lastAudioTime { maxCallbackGap = max(maxCallbackGap, time - lastAudioTime) }
        if let expectedAudioPTS { maxPTSGap = max(maxPTSGap, pts - expectedAudioPTS) }
        lastAudioTime = time
        expectedAudioPTS = pts + Double(frames) / rate
    }

    // The pre-operation counters are sampled on this queue. The actual prepare call starts on the control queue.
    func setPrepareStartTime(_ time: Double) { points[0].operationTime = time }

    @discardableResult
    func mark(_ stage: Stage, _ edge: Edge, operationTime: Double? = nil,
              monitor: USBInputMonitor?, pcmFrames: Int) -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        points.append(Point(stage: stage, edge: edge, operationTime: operationTime ?? now, sampleTime: now,
                            scheduled: monitor?.scheduledFrames ?? -1, dropped: monitor?.droppedFrames ?? -1,
                            underrun: monitor?.underrunFrames, pcmFrames: pcmFrames, maxCallbackGap: maxCallbackGap,
                            maxPTSGap: maxPTSGap, lastCallbackAge: lastAudioTime.map { now - $0 }))
        maxCallbackGap = 0
        maxPTSGap = 0
        guard edge == .end else { return false }
        switch stage {
        case .firstAudioWrite: firstAudioComplete = true
        case .firstVideoAppend: firstVideoComplete = true
        default: return false
        }
        return firstAudioComplete && firstVideoComplete
    }

    func publish() {
        let points = points, number = number
        Self.loggingQueue.async {
            let locale = Locale(identifier: "en_US_POSIX")
            func numberText(_ value: Double) -> String { String(format: "%.6f", locale: locale, value) }
            let lines = points.map { p in
                let underrun = p.underrun.map { String($0) } ?? "-1"
                let age = p.lastCallbackAge.map { $0 * 1000 } ?? -1
                return ["startup.phase stage=\(p.stage.rawValue) edge=\(p.edge.rawValue) trace=\(number)",
                        "opUptime=\(numberText(p.operationTime)) sampleUptime=\(numberText(p.sampleTime))",
                        "scheduled=\(p.scheduled) dropped=\(p.dropped) underrun=\(underrun) pcmFrames=\(p.pcmFrames)",
                        "maxCallbackGapMs=\(numberText(p.maxCallbackGap * 1000)) maxPTSGapMs=\(numberText(p.maxPTSGap * 1000))",
                        "lastCallbackAgeMs=\(numberText(age))"].joined(separator: " ")
            }
            // AudioDiagnostics bounds each event to 2048 characters. Keep every individual phase legible.
            for start in stride(from: 0, to: lines.count, by: 4) {
                AudioDiagnostics.shared.record(lines[start..<min(start + 4, lines.count)].joined(separator: "\n"))
            }
        }
    }
}
