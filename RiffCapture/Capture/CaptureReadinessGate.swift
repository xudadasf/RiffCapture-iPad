import Foundation

struct CaptureRouteWait {
    enum Result: Equatable { case waiting, matched, timedOut, cancelled }
    let generation: Int
    let inputUID: String
    let deadline: Double

    func evaluate(generation current: Int, actualInputUID: String?, now: Double) -> Result {
        guard current == generation else { return .cancelled }
        if actualInputUID == inputUID { return .matched }
        return now >= deadline ? .timedOut : .waiting
    }
}

/// Updated only by actual, validated capture callbacks. Silence is valid audio.
struct CaptureReadinessGate {
    let mode: RecordingMode

    init(mode: RecordingMode = .video) { self.mode = mode }

    private static let maximumGap = 0.75
    private(set) var audioCallbacks = 0
    private(set) var audioFrames = 0
    private(set) var videoFrames = 0
    private(set) var firstAudioHostTime: Double?
    private(set) var lastAudioHostTime: Double?
    private(set) var firstVideoHostTime: Double?
    private(set) var lastVideoHostTime: Double?
    private var lastAudioPTS: Double?
    private var lastVideoPTS: Double?

    mutating func recordAudio(frames: Int, pts: Double, hostTime: Double) {
        guard frames > 0, pts.isFinite, hostTime.isFinite,
              lastAudioPTS.map({ pts > $0 }) ?? true else { return }
        if lastAudioHostTime.map({ hostTime - $0 > Self.maximumGap }) ?? true {
            firstAudioHostTime = hostTime
            audioCallbacks = 0
            audioFrames = 0
        }
        lastAudioPTS = pts
        lastAudioHostTime = hostTime
        audioCallbacks += 1
        audioFrames += frames
    }

    mutating func recordVideo(pts: Double, hostTime: Double) {
        guard pts.isFinite, hostTime.isFinite, lastVideoPTS.map({ pts > $0 }) ?? true else { return }
        if lastVideoHostTime.map({ hostTime - $0 > Self.maximumGap }) ?? true {
            firstVideoHostTime = hostTime
            videoFrames = 0
        }
        lastVideoPTS = pts
        lastVideoHostTime = hostTime
        videoFrames += 1
    }

    func isReady(at now: Double) -> Bool {
        guard audioCallbacks >= 3, audioFrames > 0, let firstAudioHostTime, let lastAudioHostTime,
              lastAudioHostTime - firstAudioHostTime >= 0.15, now >= lastAudioHostTime,
              now - lastAudioHostTime <= Self.maximumGap else { return false }
        if mode == .audioOnly { return true }
        guard videoFrames >= 3, let firstVideoHostTime, let lastVideoHostTime,
              lastVideoHostTime - firstVideoHostTime >= 0.10 else { return false }
        return now >= lastVideoHostTime && now - lastVideoHostTime <= Self.maximumGap
    }

    func stalledStream(at now: Double, timeout: Double = 1.5) -> String? {
        guard let lastAudioHostTime, now - lastAudioHostTime <= timeout else { return "音频输入" }
        if mode == .audioOnly { return nil }
        guard let lastVideoHostTime, now - lastVideoHostTime <= timeout else { return "摄像头" }
        return nil
    }
}
