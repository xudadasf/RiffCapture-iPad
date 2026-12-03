import AVFoundation

/// Confined to CaptureService.sampleQueue. Valid silent PCM counts as working input.
struct AudioInputStats {
    private(set) var frames = 0
    private(set) var callbacks = 0
    private(set) var lastHostTime: Double = 0
    private var lastCallbackHostTime: Double = 0
    private var lastAnalysisTime: Double = 0
    private var format: AudioStreamBasicDescription?
    private var signal = Signal.waiting
    private var rejectedCallbacks = 0

    private enum Signal {
        case waiting, unreadable, unsupported, nonfinite, silent
        case level(peak: Double, rms: Double)
    }

    mutating func record(_ sample: CMSampleBuffer) {
        let now = ProcessInfo.processInfo.systemUptime
        callbacks += 1
        lastCallbackHostTime = now
        let count = CMSampleBufferGetNumSamples(sample)
        guard CMSampleBufferIsValid(sample), CMSampleBufferDataIsReady(sample), count > 0,
              let description = CMSampleBufferGetFormatDescription(sample),
              let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              stream.pointee.mFormatID == kAudioFormatLinearPCM,
              stream.pointee.mSampleRate.isFinite, stream.pointee.mSampleRate > 0,
              stream.pointee.mChannelsPerFrame > 0, stream.pointee.mBytesPerFrame > 0,
              let data = CMSampleBufferGetDataBuffer(sample), CMBlockBufferGetDataLength(data) > 0 else {
            rejectedCallbacks += 1
            signal = .unreadable
            return
        }
        frames += count
        lastHostTime = now
        format = stream.pointee
        guard lastAnalysisTime == 0 || now - lastAnalysisTime >= 0.25 else { return }
        lastAnalysisTime = now
        guard (1...16).contains(stream.pointee.mChannelsPerFrame),
              let audioFormat = AVAudioFormat(streamDescription: stream),
              let buffer = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(min(count, 64))) else {
            signal = .unsupported
            return
        }
        buffer.frameLength = buffer.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(buffer.frameLength), into: buffer.mutableAudioBufferList) == noErr else {
            signal = .unreadable
            return
        }
        let channels = Int(audioFormat.channelCount)
        let stride = audioFormat.isInterleaved ? channels : 1
        var peak = 0.0
        var energy = 0.0
        var values = 0
        for channel in 0..<channels {
            let plane = audioFormat.isInterleaved ? 0 : channel
            for frame in 0..<Int(buffer.frameLength) {
                let index = frame * stride + (audioFormat.isInterleaved ? channel : 0)
                let value: Double
                switch audioFormat.commonFormat {
                case .pcmFormatFloat32: value = Double(buffer.floatChannelData![plane][index])
                case .pcmFormatInt16: value = Double(buffer.int16ChannelData![plane][index]) / 32768
                case .pcmFormatInt32: value = Double(buffer.int32ChannelData![plane][index]) / 2147483648
                default: signal = .unsupported; return
                }
                guard value.isFinite else { signal = .nonfinite; return }
                peak = max(peak, abs(value))
                energy += value * value
                values += 1
            }
        }
        signal = peak == 0 ? .silent : .level(peak: peak, rms: sqrt(energy / Double(max(values, 1))))
    }

    var description: String {
        let now = ProcessInfo.processInfo.systemUptime
        func time(_ value: Double) -> String {
            value == 0 ? "尚无" : String(format: "uptime %.3f s · 距今 %.2f s", value, max(0, now - value))
        }
        let formatText = format.map {
            String(format: "%.0f Hz · %u 声道 · %u bit · format=0x%08X flags=0x%08X", $0.mSampleRate, $0.mChannelsPerFrame, $0.mBitsPerChannel, $0.mFormatID, $0.mFormatFlags)
        } ?? "尚未收到有效音频格式"
        let signalText: String
        switch signal {
        case .waiting: signalText = "尚未收到音频回调"
        case .unreadable: signalText = "最新数据不可读取；查看有效 PCM 的最后时刻"
        case .unsupported: signalText = "PCM 回调有效；当前类型未进行信号抽样"
        case .nonfinite: signalText = "PCM 回调已到达；抽样含非有限值"
        case .silent: signalText = "抽样为静音（PCM 回调有效，不代表未连接）"
        case .level(let peak, let rms):
            signalText = String(format: "抽样峰值 %.1f dBFS · RMS %.1f dBFS", 20 * log10(peak), 20 * log10(max(rms, Double.leastNonzeroMagnitude)))
        }
        return "回调 \(callbacks) 次 · 有效 PCM \(frames) 帧 · 无效回调 \(rejectedCallbacks) 次\n最后回调：\(time(lastCallbackHostTime))\n最后有效 PCM：\(time(lastHostTime))\n\(formatText)\n\(signalText)"
    }
}
