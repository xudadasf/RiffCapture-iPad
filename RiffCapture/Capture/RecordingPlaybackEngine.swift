import AVFoundation

struct RecordingPlaybackPlan {
    var backingURL: URL?
    var backingDisplayName: String?
    var scoreAudioURL: URL?
    var scoreClickURL: URL?
    var scoreOverlayURL: URL?
    var backingSourceStartSeconds: Double = 0
    var bpm: Double = 120
    var beatsPerBar: Int = 4
    var beatUnit: Int = 4
    var scoreCountInBoundaries: [Double]?
    var countInEnabled = true
    var metronomeEnabled = false
    var scoreAudioEnabled = false
    var backingVolume: Float = 0.65
    var scoreVolume: Float = 0.5
    var clickVolume: Float = 0.7

    func validate() throws {
        guard bpm.isFinite, bpm > 0, bpm <= 1_000,
              (1...32).contains(beatsPerBar), [1, 2, 4, 8, 16, 32, 64].contains(beatUnit),
              backingSourceStartSeconds.isFinite, backingSourceStartSeconds >= 0,
              [backingVolume, scoreVolume, clickVolume].allSatisfy({ $0.isFinite && (0...1).contains($0) }) else {
            throw CaptureError.message("录制的速度、拍号、预备拍或音量设置无效。")
        }
        let times = countInBoundaries
        guard times.count == beatsPerBar + 1, times.first == 0, let end = times.last, end <= 120,
              zip(times, times.dropFirst()).allSatisfy({ pair in pair.0 < pair.1 && pair.1.isFinite }) else {
            throw CaptureError.message("预备小节的时长或拍点无效。")
        }
    }

    var secondsPerBeat: Double { 60 / bpm * 4 / Double(beatUnit) }
    var countInBoundaries: [Double] {
        scoreCountInBoundaries ?? (0...beatsPerBar).map { Double($0) * secondsPerBeat }
    }
}

/// This schedule is shared by the audio nodes, sample gate and display clock.
struct RecordingSchedule {
    let countInStartHostTime: UInt64
    let recordingStartHostTime: UInt64
    private let countInBeatTimes: [UInt64]

    init(plan: RecordingPlaybackPlan, countInDuration: Double, nowHostTime: UInt64) {
        countInStartHostTime = nowHostTime + AVAudioTime.hostTime(forSeconds: 0.25)
        recordingStartHostTime = countInStartHostTime + AVAudioTime.hostTime(forSeconds: countInDuration)
        countInBeatTimes = plan.countInEnabled ? plan.countInBoundaries.dropLast().map {
            AVAudioTime.hostTime(forSeconds: ($0 * RecordingMetronome.sampleRate).rounded() / RecordingMetronome.sampleRate)
        } : []
    }

    func elapsed(at hostTime: UInt64) -> Double {
        if hostTime >= recordingStartHostTime {
            return AVAudioTime.seconds(forHostTime: hostTime - recordingStartHostTime)
        }
        return -AVAudioTime.seconds(forHostTime: recordingStartHostTime - hostTime)
    }

    func countInBeat(at hostTime: UInt64) -> Int? {
        guard hostTime >= countInStartHostTime, hostTime < recordingStartHostTime else { return nil }
        return countInBeatTimes.lastIndex(where: { $0 <= hostTime - countInStartHostTime }).map { $0 + 1 }
    }

    static var currentHostTime: UInt64 {
        CMClockConvertHostTimeToSystemUnits(CMClockGetTime(CMClockGetHostTimeClock()))
    }
}

/// Output graph for the transport and optional live copies of the captured USB signal.
/// All methods are called on CaptureService's control queue.
final class RecordingPlaybackEngine {
    private let engine: AVAudioEngine
    private let countInPlayer = AVAudioPlayerNode()
    private let clickPlayer = AVAudioPlayerNode()
    private let backingPlayer = AVAudioPlayerNode()
    private let scorePlayer = AVAudioPlayerNode()
    private var files: [AVAudioFile] = []
    private var plan: RecordingPlaybackPlan?
    private(set) var monitor: USBInputMonitor?
    private(set) var countInDuration: Double = 0
    private(set) var isScheduled = false
    var isRunning: Bool { engine.isRunning }

    func ownsNotification(_ object: Any?) -> Bool {
        (object as? AVAudioEngine) === engine
    }
    var isPlaying: Bool {
        engine.isRunning && (monitor != nil || engine.attachedNodes.contains { ($0 as? AVAudioPlayerNode)?.isPlaying == true })
    }

    init(engine: AVAudioEngine = AVAudioEngine()) {
        self.engine = engine
    }

    func startMonitoring(inputUID: String, format: AVAudioFormat, gain: Float) throws -> USBInputMonitor {
        let stream = try USBInputMonitor(inputUID: inputUID, format: format)
        engine.attach(stream.node)
        engine.connect(stream.node, to: engine.mainMixerNode, format: format)
        monitor = stream
        stream.node.volume = gain
        do {
            try startOutputIfNeeded(for: "软件返听")
            return stream
        } catch {
            stopMonitoring()
            throw error
        }
    }

    func stopMonitoring() {
        guard let monitor else { return }
        monitor.node.volume = 0
        engine.detach(monitor.node)
        self.monitor = nil
        if plan == nil { engine.stop() }
    }

    func prepare(_ plan: RecordingPlaybackPlan) throws {
        try plan.validate()
        let bar = try RecordingMetronome.makeBar(boundaries: plan.countInBoundaries)
        countInDuration = plan.countInEnabled ? Double(bar.frameLength) / bar.format.sampleRate : 0
        let hardware = engine.outputNode.outputFormat(forBus: 0)
        guard hardware.sampleRate > 0, hardware.channelCount > 0 else {
            throw CaptureError.message("当前设备没有可用的监听输出。")
        }
        self.plan = plan
        if plan.countInEnabled {
            engine.attach(countInPlayer)
            engine.connect(countInPlayer, to: engine.mainMixerNode, format: bar.format)
            countInPlayer.scheduleBuffer(bar)
            countInPlayer.volume = plan.clickVolume
        }

        if let click = plan.scoreClickURL {
            try scheduleFile(click, on: clickPlayer)
        } else {
            engine.attach(clickPlayer)
            engine.connect(clickPlayer, to: engine.mainMixerNode, format: bar.format)
            clickPlayer.scheduleBuffer(bar, at: nil, options: .loops)
        }
        if let backing = plan.backingURL {
            try scheduleFile(backing, on: backingPlayer, sourceStart: plan.backingSourceStartSeconds)
            backingPlayer.volume = plan.backingVolume
        }
        if let score = plan.scoreAudioURL { try scheduleFile(score, on: scorePlayer) }
        setEnabled(metronome: plan.metronomeEnabled, scoreAudio: plan.scoreAudioEnabled)
        try startOutputIfNeeded(for: "录制播放")
    }

    private func startOutputIfNeeded(for purpose: String) throws {
        // Input is delivered by AVCaptureAudioDataOutput. Accessing inputNode here
        // would create a second hardware input path just to inspect its format.
        let format = engine.outputNode.outputFormat(forBus: 0)
        let context = "\(purpose) engine output=\(format.sampleRate)Hz/\(format.channelCount)ch; inputNode=unused (AVCaptureAudioDataOutput)"
        if engine.isRunning {
            AudioDiagnostics.shared.record("\(context); reuse isRunning=true")
            return
        }
        do {
            engine.prepare()
            try engine.start()
            AudioDiagnostics.shared.record("\(context); engine.start OK; isRunning=\(engine.isRunning)")
        } catch {
            AudioDiagnostics.shared.record("\(context); engine.start failed; isRunning=\(engine.isRunning)", error: error)
            throw error
        }
    }

    func schedule(_ schedule: RecordingSchedule) {
        guard let plan, engine.isRunning, !isScheduled else { return }
        if plan.countInEnabled { countInPlayer.play(at: AVAudioTime(hostTime: schedule.countInStartHostTime)) }
        let time = AVAudioTime(hostTime: schedule.recordingStartHostTime)
        clickPlayer.play(at: time)
        if plan.backingURL != nil { backingPlayer.play(at: time) }
        if plan.scoreAudioURL != nil { scorePlayer.play(at: time) }
        isScheduled = true
    }

    func setEnabled(metronome: Bool, scoreAudio: Bool) {
        guard let plan else { return }
        clickPlayer.volume = metronome ? plan.clickVolume : 0
        if plan.scoreAudioURL != nil { scorePlayer.volume = scoreAudio ? plan.scoreVolume : 0 }
    }

    func stop() {
        // stop() cancels future scheduled buffers as well as already audible playback.
        plan = nil
        if monitor == nil { engine.stop() }
        for player in [countInPlayer, clickPlayer, backingPlayer, scorePlayer] where engine.attachedNodes.contains(player) {
            player.stop()
            engine.detach(player)
        }
        files.removeAll()
        isScheduled = false
    }

    private func scheduleFile(_ url: URL, on player: AVAudioPlayerNode, sourceStart: Double = 0) throws {
        let file = try AVAudioFile(forReading: url)
        guard sourceStart < Double(file.length) / file.processingFormat.sampleRate else {
            throw CaptureError.message("音频为空，或伴奏起点超出文件时长。")
        }
        let start = AVAudioFramePosition((sourceStart * file.processingFormat.sampleRate).rounded())
        guard file.length > 0, start >= 0, start < file.length else {
            throw CaptureError.message("音频为空，或伴奏起点超出文件时长。")
        }
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: file.processingFormat)
        var frame = start
        // scheduleSegment uses a UInt32 frame count; enqueue long files without truncation.
        while frame < file.length {
            let count = AVAudioFrameCount(min(file.length - frame, Int64(UInt32.max)))
            player.scheduleSegment(file, startingFrame: frame, frameCount: count, at: nil)
            frame += Int64(count)
        }
        files.append(file)
    }
}
