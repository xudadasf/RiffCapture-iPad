import AVFoundation

enum USBMonitorMode: String, CaseIterable {
    case off = "关闭"
    case hardware = "硬件直听"
    case software = "软件返听"
}

/// The capture queue writes complete PCM blocks. The mixer pulls exactly as many frames as it needs.
final class USBInputMonitor {
    let node: AVAudioSourceNode
    let inputUID: String
    let format: AVAudioFormat
    private final class Storage {
        let fifo: OpaquePointer
        let capacity: UInt32

        init(format: AVAudioFormat) throws {
            capacity = max(4096, UInt32(format.sampleRate.rounded(.up)))
            guard let fifo = RCMonitorFIFOCreate(format.channelCount, capacity) else {
                throw CaptureError.message("无法分配 USB 返听缓冲。")
            }
            self.fifo = fifo
        }

        deinit { RCMonitorFIFODestroy(fifo) }
    }

    private let storage: Storage
    private var source: (description: CMFormatDescription, format: AVAudioFormat)?
    private var scratch: AVAudioPCMBuffer?
    private var outputBuffer: AVAudioPCMBuffer?
    private var converter: AVAudioConverter?
    private let jitterBudgetFrames: UInt32
    private var previousBlockLength: UInt32 = 0
    // The capture queue owns scheduled/dropped. The C render callback counts underflow atomically.
    private(set) var scheduledFrames = 0
    private(set) var droppedFrames = 0
    var underrunFrames: UInt64 { RCMonitorFIFOUnderrunFrames(storage.fifo) }

    init(inputUID: String, format: AVAudioFormat) throws {
        guard format.commonFormat == .pcmFormatFloat32, !format.isInterleaved,
              format.sampleRate > 0, format.sampleRate < Double(UInt32.max / 2) else {
            throw CaptureError.message("软件返听需要分声道的 Float32 混音格式。")
        }
        let storage = try Storage(format: format)
        self.storage = storage
        jitterBudgetFrames = UInt32((format.sampleRate * 0.010).rounded(.up))
        self.inputUID = inputUID
        self.format = format
        // The render closure retains the FIFO until the engine has finished using the source.
        node = AVAudioSourceNode(format: format) { silence, _, frames, buffers in
            var copied: UInt32 = 0
            let status = RCMonitorFIFORender(storage.fifo, buffers, frames, &copied)
            silence.pointee = ObjCBool(copied == 0)
            return status
        }
    }

    static func allows(input: AVAudioSession.Port?, inputName: String = "", outputs: [AVAudioSession.Port]) -> Bool {
        CaptureInputPolicy.isUSB(type: input, name: inputName) && !outputs.isEmpty
            && outputs.allSatisfy { $0 == .usbAudio || $0 == .headphones }
    }

    func matches(_ route: AVAudioSessionRouteDescription) -> Bool {
        guard let input = route.inputs.first, input.uid == inputUID else { return false }
        return Self.allows(input: input.portType, inputName: input.portName, outputs: route.outputs.map(\.portType))
    }

    func append(_ sample: CMSampleBuffer) throws {
        let frames = CMSampleBufferGetNumSamples(sample)
        guard frames > 0, let frameCount = Int32(exactly: frames), frames <= Int(storage.capacity) else {
            throw CaptureError.message("无法读取 USB 返听采样。")
        }
        let sourceFormat = try prepareFormat(for: sample)
        let length = AVAudioFrameCount(frameCount)
        let output = try Self.buffer(&outputBuffer, format: format, length: length)
        let input: AVAudioPCMBuffer
        if converter == nil {
            input = output
        } else {
            input = try Self.buffer(&scratch, format: sourceFormat, length: length)
        }
        input.frameLength = length
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: frameCount,
                                                           into: input.mutableAudioBufferList) == noErr else {
            throw CaptureError.message("无法复制 USB 返听采样。")
        }
        if let converter {
            try converter.convert(to: output, from: input)
            guard output.frameLength == length else {
                throw CaptureError.message("USB 返听转换未输出完整的采样块。")
            }
        }
        // Allow ~10 ms of bunched callbacks, or two blocks for devices with larger packets.
        // This is a ceiling; the renderer still reads the first available frame immediately.
        let limit = max(jitterBudgetFrames, 2 * max(previousBlockLength, length))
        previousBlockLength = length
        if RCMonitorFIFOWriteBlock(storage.fifo, output.audioBufferList, length, limit) == length {
            scheduledFrames += frames
        } else {
            droppedFrames += frames
        }
    }

    private func prepareFormat(for sample: CMSampleBuffer) throws -> AVAudioFormat {
        guard let description = CMSampleBufferGetFormatDescription(sample) else {
            throw CaptureError.message("无法读取 USB 输入格式。")
        }
        if let source, source.description === description || CFEqual(source.description, description) {
            return source.format
        }
        guard let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description),
              asbd.pointee.mFormatID == kAudioFormatLinearPCM, let input = AVAudioFormat(streamDescription: asbd),
              input.sampleRate == format.sampleRate, input.channelCount == format.channelCount else {
            throw CaptureError.message("USB 输入格式已改变，请重新启用返听。")
        }
        if input == format {
            converter = nil
        } else {
            guard let next = AVAudioConverter(from: input, to: format) else {
                throw CaptureError.message("当前 USB 采样格式无法用于返听。")
            }
            converter = next
        }
        source = (description, input)
        scratch = nil
        return input
    }

    private static func buffer(_ cached: inout AVAudioPCMBuffer?, format: AVAudioFormat,
                               length: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        if let cached, cached.frameCapacity >= length { return cached }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: length) else {
            throw CaptureError.message("无法分配 USB 返听采样缓冲。")
        }
        cached = buffer
        return buffer
    }
}
