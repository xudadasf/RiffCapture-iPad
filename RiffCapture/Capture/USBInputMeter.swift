import AVFoundation
import Combine

struct USBInputMeterReading: Equatable {
    let leftDB: Double
    let rightDB: Double?
    let leftPeakDB: Double
    let rightPeakDB: Double?
}

final class USBInputMeter: ObservableObject {
    @Published private(set) var reading: USBInputMeterReading?

    // Only the small meter view subscribes; updates arrive on the main queue.
    func display(_ value: USBInputMeterReading?) {
        if reading != value { reading = value }
    }
}

/// Owned by the capture sample queue. Measures the first two channels before any monitor gain or mix.
struct USBInputMeterAnalyzer {
    private struct Power {
        var energy = 0.0
        var peak = 0.0
    }

    private struct Channel {
        var window = Power()
        var heldDB = -96.0
        var peakTime = 0.0

        mutating func add(_ block: Power) {
            window.energy += block.energy
            window.peak = max(window.peak, block.peak)
        }

        mutating func finish(frames: Int, time: Double) -> (rms: Double, peak: Double) {
            let rms = max(-96, 10 * log10(window.energy / Double(frames)))
            let peak = max(-96, 20 * log10(window.peak))
            let decayed = max(-96, heldDB - 24 * max(0, time - peakTime - 0.8))
            let result = max(peak, decayed)
            if peak >= decayed {
                heldDB = peak
                peakTime = time
            }
            window = Power()
            return (rms, result)
        }
    }

    private var scratch: AVAudioPCMBuffer?
    private var left = Channel()
    private var right = Channel()
    private var windowFrames = 0
    private(set) var lastPublication: Double?

    mutating func measure(_ sample: CMSampleBuffer, format: AVAudioFormat, at time: Double) -> USBInputMeterReading? {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, let count = Int32(exactly: frames), format.channelCount > 0 else { return nil }
        let length = AVAudioFrameCount(count)
        if scratch?.format != format || (scratch?.frameCapacity ?? 0) < length {
            scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length)
        }
        guard let scratch else { return nil }
        scratch.frameLength = length
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: count,
                                                           into: scratch.mutableAudioBufferList) == noErr else { return nil }
        let buffers = UnsafeMutableAudioBufferListPointer(scratch.mutableAudioBufferList)
        let stride = format.isInterleaved ? Int(format.channelCount) : 1
        func power(channel: Int) -> Power? {
            let plane = format.isInterleaved ? 0 : channel
            let offset = format.isInterleaved ? channel : 0
            guard let data = buffers[plane].mData else { return nil }
            func scan<T>(_ type: T.Type, normalized: (T) -> Double) -> Power? {
                let samples = data.assumingMemoryBound(to: type).advanced(by: offset)
                var block = Power()
                for frame in 0..<frames {
                    let value = normalized(samples[frame * stride])
                    guard value.isFinite else { return nil }
                    block.energy += value * value
                    block.peak = max(block.peak, abs(value))
                }
                return block
            }
            switch format.commonFormat {
            case .pcmFormatInt16: return scan(Int16.self) { Double($0) / 32768 }
            case .pcmFormatInt32: return scan(Int32.self) { Double($0) / 2147483648 }
            case .pcmFormatFloat32: return scan(Float.self) { Double($0) }
            case .pcmFormatFloat64: return scan(Double.self) { $0 }
            default: return nil
            }
        }
        guard let leftBlock = power(channel: 0) else { return nil }
        let stereo = format.channelCount >= 2
        if stereo {
            guard let rightBlock = power(channel: 1) else { return nil }
            right.add(rightBlock)
        }
        left.add(leftBlock)
        windowFrames += frames
        if let lastPublication, time - lastPublication < 1.0 / 16 { return nil }
        lastPublication = time
        let l = left.finish(frames: windowFrames, time: time)
        let r = stereo ? right.finish(frames: windowFrames, time: time) : nil
        windowFrames = 0
        return USBInputMeterReading(leftDB: l.rms, rightDB: r?.rms, leftPeakDB: l.peak, rightPeakDB: r?.peak)
    }
}
