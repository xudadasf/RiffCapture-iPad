import AVFoundation

enum RecordingMetronome {
    static let tempoRange = 30...300
    static let sampleRate = 48_000.0

    // The monitor's click is scheduled at T0. Preserve that source separately from the recorded input.
    static func saveTrack(in directory: URL, seconds: Double, plan: RecordingPlaybackPlan, scoreClick: AVAudioFile?) throws {
        let destination = directory.appendingPathComponent("metronome.caf")
        let temporary = directory.appendingPathComponent(".metronome-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let buffer: AVAudioPCMBuffer
        if let scoreClick {
            guard let scratch = AVAudioPCMBuffer(pcmFormat: scoreClick.processingFormat, frameCapacity: 8192) else {
                throw CaptureError.message("无法分配节拍音轨缓冲。")
            }
            buffer = scratch
        } else {
            buffer = try makeBar(boundaries: plan.countInBoundaries)
        }
        var remaining = AVAudioFramePosition((seconds * buffer.format.sampleRate).rounded(.up))
        if let scoreClick { remaining = min(remaining, scoreClick.length) }
        guard remaining > 0 else { throw CaptureError.message("节拍音轨时长无效。") }
        do {
            let target = try AVAudioFile(forWriting: temporary, settings: buffer.format.settings)
            while remaining > 0 {
                let count = AVAudioFrameCount(min(remaining, AVAudioFramePosition(buffer.frameCapacity)))
                if let scoreClick {
                    try scoreClick.read(into: buffer, frameCount: count)
                    guard buffer.frameLength == count else { throw CaptureError.message("谱子节拍文件不完整。") }
                } else {
                    buffer.frameLength = count
                }
                try target.write(from: buffer)
                remaining -= AVAudioFramePosition(count)
            }
        }
        try FileManager.default.moveItem(at: temporary, to: destination)
    }

    static func makeBar(bpm: Int) throws -> AVAudioPCMBuffer {
        guard tempoRange.contains(bpm) else {
            throw CaptureError.message("节拍器速度需在 30 至 300 BPM 之间。")
        }
        return try makeBar(bpm: Double(bpm), beatsPerBar: 4, beatUnit: 4)
    }

    static func makeBar(bpm: Double, beatsPerBar: Int, beatUnit: Int) throws -> AVAudioPCMBuffer {
        let plan = RecordingPlaybackPlan(bpm: bpm, beatsPerBar: beatsPerBar, beatUnit: beatUnit)
        try plan.validate()
        return try makeBar(boundaries: plan.countInBoundaries)
    }

    static func makeBar(boundaries: [Double]) throws -> AVAudioPCMBuffer {
        guard let duration = boundaries.last, duration > 0, duration <= 120 else {
            throw CaptureError.message("预备小节时长无效。")
        }
        let frameCount = AVAudioFrameCount((duration * sampleRate).rounded())
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
              let samples = buffer.floatChannelData?[0] else {
            throw CaptureError.message("无法准备节拍器声音。")
        }
        buffer.frameLength = frameCount
        samples.initialize(repeating: 0, count: Int(frameCount))

        for (beat, interval) in zip(boundaries, boundaries.dropFirst()).enumerated() {
            let start = Int((interval.0 * sampleRate).rounded())
            let end = Int((interval.1 * sampleRate).rounded())
            let clickFrames = min(Int(sampleRate * 0.035), Int(Double(end - start) * 0.45))
            let frequency = beat == 0 ? 2_600.0 : 1_100.0
            let amplitude = beat == 0 ? 0.8 : 0.45
            for frame in 0..<clickFrames {
                let seconds = Double(frame) / sampleRate
                let envelope = exp(-110 * seconds) * min(1, Double(clickFrames - frame) / 96)
                samples[start + frame] = Float(amplitude * envelope * sin(2 * .pi * frequency * seconds))
            }
        }
        return buffer
    }
}
