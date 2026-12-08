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
    private let eventLock = NSLock()
    private var reportEvents: [ErrorReportEvent] = []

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
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            for entry in entries {
                if let date = formatter.date(from: entry.timestamp), date.timeIntervalSinceNow >= -86_400 {
                    rememberShareableEvent(date: date, event: entry.event, state: entry.state, error: entry.error, earlierRun: true)
                }
            }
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
        rememberShareableEvent(date: now, event: eventText, state: observedState, error: errorText)
        queue.async { [self] in
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            entries.append(Entry(timestamp: formatter.string(from: now), uptime: uptime, launch: launch,
                                 event: eventText, state: observedState, error: errorText))
            if entries.count > maximumEntries { entries.removeFirst(entries.count - maximumEntries) }
            persist()
        }
    }

    private func rememberShareableEvent(date: Date, event: String, state: String, error: String?, earlierRun: Bool = false) {
        guard let item = ErrorReportEvent(date: date, event: event, state: state, error: error, earlierRun: earlierRun) else { return }
        eventLock.withLock {
            if item.kind == "monitor.frames", reportEvents.last?.kind == item.kind { reportEvents.removeLast() }
            reportEvents.append(item)
            if reportEvents.count > 64 { reportEvents.removeFirst() }
        }
    }

    /// Called only when opening the reporting sheet. The history lock never covers file or hardware I/O.
    func reportSnapshot(page: ErrorReportPage, phase: CapturePhase? = nil, source: CaptureAudioSource? = nil,
                        mode: RecordingMode? = nil, monitor: USBMonitorMode? = nil) -> String {
        let now = Date()
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.dateFormat = "MM-dd HH:mm:ss"
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        var lines = ["RiffCapture 错误报告", "版本　\(version)（\(build)）",
                     "设备　\(ErrorReport.device) · iPadOS \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                     "时间　\(formatter.string(from: now))", "入口　\(page.rawValue)"]
        let phases: [CapturePhase: String] = [.idle: "空闲", .preparing: "准备中", .ready: "就绪", .countingIn: "预备拍",
                                              .recording: "录制中", .finishing: "收尾中", .failed: "失败"]
        var status: [String] = []
        if let phase, let label = phases[phase] { status.append(label) }
        if let source { status.append(source == .usb ? "USB 输入" : "内置麦克风") }
        if let mode { status.append(mode == .video ? "视频" : "纯音频") }
        if let monitor { status.append("监听 " + monitor.rawValue) }
        if !status.isEmpty { lines.append("采集状态　" + status.joined(separator: " · ")) }
        lines.append(ErrorReport.currentRoute())
        let history = eventLock.withLock { reportEvents }
            .filter { (0...86_400).contains(now.timeIntervalSince($0.date)) }
            .sorted { $0.date < $1.date }
        var selected = Array(history.indices.suffix(6))
        let relevant = history.indices.last { i in
            let event = history[i]
            guard event.failure else { return false }
            switch page {
            case .editor: return event.kind.hasPrefix("editor.")
            case .playback: return event.kind.hasPrefix("playback.") || event.kind.hasPrefix("audio.preview.")
            default: return true
            }
        }
        if let relevant, !selected.contains(relevant) { selected.insert(relevant, at: 0) }
        lines += ["", "近期事件（24 小时内）"]
        if selected.isEmpty { lines.append("没有相关记录") }
        for i in selected {
            let entry = history[i]
            let earlier = entry.earlierRun ? "（先前运行）" : ""
            lines.append("\(time.string(from: entry.date)) \(earlier)\(entry.text)")
        }
        return lines.joined(separator: "\n")
    }

    static func shareableReport(snapshot: String, symptom: String) -> String {
        let description = symptom.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1000)
        return snapshot + "\n\n用户描述\n" + (description.isEmpty ? "未填写" : String(description))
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
