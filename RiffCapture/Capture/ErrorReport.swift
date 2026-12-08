import AVFoundation
import Darwin
import Foundation

enum ErrorReportPage: String {
    case recording = "录制", library = "录制列表", editor = "编辑", playback = "回放"
}

/// Only allowlisted descriptions and numeric error codes are kept in a shareable event.
struct ErrorReportEvent {
    let date: Date
    let kind: String
    let text: String
    let failure: Bool
    let earlierRun: Bool

    private static let names = [
            "capture.prepare": "准备采集", "capture.ready": "持续收到有效采样",
            "capture.actualInputMatched": "实际输入已匹配", "capture.recordArmed": "已安排录制起点",
            "capture.prepareFailed": "采集准备失败", "capture.preferredInputFailed": "选择输入失败",
            "capture.activationFailed": "音频会话启用失败", "capture.configurationFailed": "配置采集设备失败",
            "capture.runtimeError": "采集设备运行错误", "capture.interrupted": "采集中断",
            "capture.stalled": "采样停流", "capture.sampleFailure": "采样中断",
            "capture.recordStartRejected": "录制启动被拒绝", "capture.recordStartFailed": "录制启动失败",
            "capture.monitorStopped": "软件返听停止", "monitor.frames": "软件返听", "capture.routeChanged": "音频路由改变",
            "capture.filesFinished": "录制文件已生成", "capture.finishFailed": "录制收尾失败",
            "capture.releaseFailed": "释放音频失败", "capture.released": "音频已释放",
            "capture.audioInterruption": "系统音频中断", "capture.mediaServicesReset": "系统音频服务重置",
            "audio.preview.setActive(true).failed": "回放音频会话启用失败",
            "editor.prepare.failed": "编辑器准备失败", "editor.preview.failed": "编辑预览失败",
            "editor.export.failed": "编辑导出失败", "playback.failed": "回放失败",
            "ui.import.failed": "导入素材失败", "ui.createRecording.failed": "创建录制失败"
        ]
    init?(date: Date, event: String, state: String, error: String?, earlierRun: Bool = false) {
        let kind = String(event.prefix { !$0.isWhitespace })
        guard var description = Self.names[kind] else { return nil }
        let failed = error != nil || kind.hasSuffix("Failed") || kind.hasSuffix(".failed")
            || ["capture.runtimeError", "capture.interrupted", "capture.stalled", "capture.sampleFailure",
                "capture.recordStartRejected"].contains(kind)
        if kind == "capture.prepare" {
            if event.contains("source=usb") { description += " · USB" }
            if event.contains("source=builtInMicrophone") { description += " · 内置麦克风" }
            if event.contains("mode=audioOnly") { description += " · 纯音频" }
            if event.contains("mode=video") { description += " · 视频" }
        } else if kind == "capture.prepareFailed" {
            for (prefix, reason) in [("未检测到 USB", "无 USB 输入"), ("检测到有线输入", "有线输入未确认为 USB"),
                                     ("系统未能切换", "路由未切换"), ("采集已启动", "未持续收到采样"),
                                     ("没有持续收到", "未持续收到采样"), ("请在系统设置", "缺少权限")] {
                if event.hasPrefix(kind + " " + prefix) { description += " · " + reason; break }
            }
        } else if kind == "capture.audioInterruption" {
            if event == "capture.audioInterruption ended" { description += "结束" }
            if event == "capture.audioInterruption began" { description += "开始" }
        } else if kind == "monitor.frames" {
            let fields = event.split(separator: " ")
            for (key, label) in [("dropped=", "丢帧"), ("underrun=", "欠载帧")] {
                if let field = fields.first(where: { $0.hasPrefix(key) }),
                   let frames = UInt64(field.dropFirst(key.count)) { description += " · \(label) \(frames)" }
            }
        } else if kind == "capture.recordArmed" || kind == "capture.filesFinished" {
            if event.contains("USB=true") { description += " · USB" }
            if event.contains("countIn=true") { description += " · 一小节预备拍" }
        } else if kind == "capture.stalled" {
            if event.hasPrefix(kind + " stream=音频输入") { description += " · 音频" }
            if event.hasPrefix(kind + " stream=摄像头") { description += " · 视频" }
        }
        if let error, let codeRange = error.range(of: #"\bcode=-?[0-9]{1,10}(?=:)"#, options: .regularExpression),
           let code = Int(error[codeRange].dropFirst(5)) { description += " · 错误码 \(code)" }
        if failed {
            // Old persisted snapshots contain port names and UIDs. Extract known port types only.
            let lines = state.split(separator: "\n")
            if let input = lines.first(where: { $0.hasPrefix("currentInputs=") }),
               let output = lines.first(where: { $0.hasPrefix("currentOutputs=") }) {
                description += " · 路由 " + ErrorReport.routeTypes(in: input) + " → " + ErrorReport.routeTypes(in: output)
            }
        }
        self.date = date
        self.kind = kind
        self.text = description
        self.failure = failed
        self.earlierRun = earlierRun
    }
}

enum ErrorReport {
    private static let ports: [(AVAudioSession.Port, String)] = [
        (.usbAudio, "USB"), (.headsetMic, "有线麦克风"), (.lineIn, "线路输入"),
        (.headphones, "有线耳机"), (.lineOut, "线路输出"), (.builtInMic, "内置麦克风"),
        (.builtInSpeaker, "扬声器"), (.builtInReceiver, "听筒"), (.bluetoothHFP, "蓝牙通话"),
        (.bluetoothA2DP, "蓝牙音频"), (.bluetoothLE, "蓝牙 LE"), (.airPlay, "AirPlay"), (.HDMI, "HDMI")
    ]

    static func routeTypes(in line: Substring) -> String {
        if line.hasSuffix("=[]") { return "无" }
        let labels = ports.compactMap { port, label -> String? in
            guard line.contains(", type=\(port.rawValue), uid=") else { return nil }
            if (port == .lineIn || port == .headsetMic),
               line.range(of: "{name=USB Audio CODEC, type=\(port.rawValue), uid=", options: .caseInsensitive) != nil {
                return "USB（\(label)）"
            }
            return label
        }
        return labels.isEmpty ? "其他" : labels.joined(separator: "、")
    }

    static func currentRoute() -> String {
        let audio = AVAudioSession.sharedInstance()
        func describe(_ devices: [AVAudioSessionPortDescription]) -> String {
            if devices.isEmpty { return "无" }
            return devices.prefix(5).map { device in
                let label = ports.first { $0.0 == device.portType }?.1 ?? "其他"
                if device.portType != .usbAudio && CaptureInputPolicy.isUSB(type: device.portType, name: device.portName) {
                    return "USB（\(label)）"
                }
                return label
            }.joined(separator: "、")
        }
        let route = audio.currentRoute
        let rate = audio.sampleRate.isFinite && (1...768_000).contains(audio.sampleRate) ? "\(Int(audio.sampleRate.rounded())) Hz" : "采样率未知"
        return "当前路由　\(describe(route.inputs)) → \(describe(route.outputs))，\(rate)，输入 \(audio.inputNumberOfChannels) 声道"
    }

    static var device: String {
        #if targetEnvironment(simulator)
        return "iPad 模拟器"
        #else
        var system = utsname()
        guard uname(&system) == 0 else { return "iPad" }
        let model = withUnsafeBytes(of: &system.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if ["iPad14,1", "iPad14,2"].contains(model) { return "iPad mini（第 6 代）" }
        return model.range(of: #"^iPad[0-9]{1,2},[0-9]{1,2}$"#, options: .regularExpression) == nil ? "iPad" : "iPad（\(model)）"
        #endif
    }

}
