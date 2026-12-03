import AVFoundation
import Foundation

/// Records observations only: this type never activates or reconfigures AVAudioSession.
final class AudioDiagnostics {
    static let shared = AudioDiagnostics(fileURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("AudioDiagnostics/recent.json"))

    private struct Entry: Codable {
        let timestamp: String
        let uptime: Double
        let launch: String
        let event: String
        let state: String
        let error: String?
    }

    private let queue = DispatchQueue(label: "com.riffcapture.audio-diagnostics", qos: .utility)
    private let fileURL: URL?
    private let maximumEntries: Int
    private let maximumBytes = 1_048_576
    private let snapshot: () -> String
    private let launch = UUID().uuidString
    private var entries: [Entry] = []
    private var persistenceIssue: String?

    // A separate file and snapshot let tests exercise persistence without changing the live session.
    init(fileURL: URL?, maximumEntries: Int = 256, snapshot: @escaping () -> String = AudioDiagnostics.sessionSnapshot) {
        self.fileURL = fileURL
        self.maximumEntries = max(1, maximumEntries)
        self.snapshot = snapshot
        guard let fileURL, FileManager.default.fileExists(atPath: fileURL.path) else { return }
        do {
            let size = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= maximumBytes else {
                persistenceIssue = "旧诊断文件超过大小上限，已忽略。"
                return
            }
            entries = Array(try JSONDecoder().decode([Entry].self, from: Data(contentsOf: fileURL)).suffix(self.maximumEntries))
        } catch { persistenceIssue = "读取历史日志失败：\(error.localizedDescription)" }
    }

    func record(_ event: String, error: Error? = nil) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let errorText = error.map { value -> String in
            let error = value as NSError
            var text = "\(error.domain) code=\(error.code): \(error.localizedDescription)"
            if let underlying = error.userInfo[NSUnderlyingErrorKey] as? NSError {
                text += " | underlying \(underlying.domain) code=\(underlying.code): \(underlying.localizedDescription)"
            }
            return String(text.prefix(2048))
        }
        let eventText = String(event.prefix(2048))
        let observedState = String(snapshot().prefix(6144))
        queue.async { [self] in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            entries.append(Entry(timestamp: formatter.string(from: now), uptime: uptime, launch: launch,
                                 event: eventText, state: observedState, error: errorText))
            if entries.count > maximumEntries { entries.removeFirst(entries.count - maximumEntries) }
            persist()
        }
    }

    /// Includes a freshly observed session separately from the immutable event snapshots.
    func report() -> String {
        queue.sync {
            var sections = ["当前会话（只读快照）\n\(snapshot())", "历史事件（按发生顺序，最多 \(maximumEntries) 条；跨 App 退出保留）"]
            if let persistenceIssue { sections.append(persistenceIssue) }
            if entries.isEmpty { sections.append("尚无诊断事件") }
            for entry in entries {
                var text = "[\(entry.timestamp)] uptime=\(String(format: "%.3f", entry.uptime)) launch=\(entry.launch)\n事件：\(entry.event)"
                if let error = entry.error { text += "\n错误：\(error)" }
                text += "\n事件时会话：\n\(entry.state)"
                sections.append(text)
            }
            return sections.joined(separator: "\n\n")
        }
    }

    private func persist() {
        guard let fileURL else { return }
        do {
            let encoder = JSONEncoder()
            var data = try encoder.encode(entries)
            while data.count > maximumBytes, entries.count > 1 {
                entries.removeFirst()
                data = try encoder.encode(entries)
            }
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: fileURL, options: .atomic)
            persistenceIssue = nil
        } catch { persistenceIssue = "保存诊断日志失败：\(error.localizedDescription)" }
    }

    static func sessionSnapshot() -> String {
        let audio = AVAudioSession.sharedInstance()
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let permission: String
        switch AVAudioApplication.shared.recordPermission {
        case .granted: permission = "granted"
        case .denied: permission = "denied"
        case .undetermined: permission = "undetermined"
        @unknown default: permission = "unknown"
        }
        let options: [(AVAudioSession.CategoryOptions, String)] = [
            (.mixWithOthers, "mixWithOthers"), (.duckOthers, "duckOthers"),
            (.allowBluetooth, "allowBluetooth"), (.defaultToSpeaker, "defaultToSpeaker"),
            (.allowBluetoothA2DP, "allowBluetoothA2DP"), (.allowAirPlay, "allowAirPlay"),
            (.interruptSpokenAudioAndMixWithOthers, "interruptSpokenAudioAndMixWithOthers")
        ]
        let optionNames = options.filter { audio.categoryOptions.contains($0.0) }.map { $0.1 }.joined(separator: ",")
        let route = audio.currentRoute
        return [
            "app=\(bundle.bundleIdentifier ?? "?") version=\(version) build=\(build)",
            "os=\(ProcessInfo.processInfo.operatingSystemVersionString)",
            "permission=\(permission) cameraPermission=\(AVCaptureDevice.authorizationStatus(for: .video).rawValue)",
            "category=\(audio.category.rawValue) mode=\(audio.mode.rawValue)",
            "options=\(audio.categoryOptions.rawValue) [\(optionNames)]",
            "sampleRate=\(audio.sampleRate) preferredSampleRate=\(audio.preferredSampleRate) ioBuffer=\(audio.ioBufferDuration) preferredIOBuffer=\(audio.preferredIOBufferDuration)",
            "channels input=\(audio.inputNumberOfChannels) output=\(audio.outputNumberOfChannels) availableInput=\(audio.isInputAvailable)",
            "latency input=\(audio.inputLatency) output=\(audio.outputLatency) outputVolume=\(audio.outputVolume)",
            "otherAudioPlaying=\(audio.isOtherAudioPlaying) secondaryAudioSilenced=\(audio.secondaryAudioShouldBeSilencedHint)",
            "availableInputs=\(ports(audio.availableInputs ?? []))",
            "preferredInput=\(ports(audio.preferredInput.map { [$0] } ?? []))",
            "currentInputs=\(ports(route.inputs))",
            "currentOutputs=\(ports(route.outputs))",
            "active 未由系统提供可读属性；以 activate/deactivate 事件及采样回调确认。"
        ].joined(separator: "\n")
    }

    private static func ports(_ ports: [AVAudioSessionPortDescription]) -> String {
        if ports.isEmpty { return "[]" }
        return ports.map { port in
            let channels = (port.channels ?? []).map { "\($0.channelNumber):\($0.channelName)" }.joined(separator: ",")
            return "{name=\(port.portName), type=\(port.portType.rawValue), uid=\(port.uid), channels=[\(channels)]}"
        }.joined(separator: "; ")
    }
}
