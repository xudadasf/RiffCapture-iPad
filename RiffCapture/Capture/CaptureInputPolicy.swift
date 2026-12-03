import AVFoundation

enum CaptureInputPolicy {
    static func isUSB(type: AVAudioSession.Port?, name: String) -> Bool {
        if type == .usbAudio { return true }
        guard type == .headsetMic || type == .lineIn else { return false }
        // This USB codec is reported as a wired microphone on the iPad mini 6.
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }
        return words == ["usb", "audio", "codec"]
    }

    static func preferredIndex(for source: CaptureAudioSource, in ports: [(type: AVAudioSession.Port, name: String)]) -> Int? {
        switch source {
        case .builtInMicrophone:
            return ports.firstIndex { $0.type == .builtInMic }
        case .usb:
            return ports.firstIndex { $0.type == .usbAudio }
                ?? ports.firstIndex { isUSB(type: $0.type, name: $0.name) }
        }
    }
}
