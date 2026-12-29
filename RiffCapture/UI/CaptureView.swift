import AVFoundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct CaptureView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var capture = CaptureService()
    @StateObject private var library = RecordingLibrary()
    @State private var selectedSource: SourceChoice = .microphone
    private enum CameraChoice: String, CaseIterable {
        case off = "关闭", rear = "后置", front = "前置"
    }
    @AppStorage("captureCameraChoice") private var cameraChoice = CameraChoice.rear
    private var recordingMode: RecordingMode { cameraChoice == .off ? .audioOnly : .video }
    @State private var showsLibrary = false
    @State private var reviewToShow: RecordingMetadata?
    @State private var showsAudioDiagnostics = false
    @State private var audioManuallyReleased = false
    @State private var lastAudioIssue: String?
    @State private var isStartingRecording = false
    private let lastScore = LastCaptureScore()
    @State private var score: CaptureScore?
    @State private var rememberWhenReady = false
    @State private var scoreState: CaptureScoreState = .loading
    private enum ImportKind { case score, backing }
    private enum SettingsTab: String, CaseIterable {
        case source, media, timing

        var title: String {
            switch self {
            case .source: return "音源"
            case .media: return "素材"
            case .timing: return "节拍器"
            }
        }
    }
    @State private var settingsTab: SettingsTab = .source
    @State private var importKind = ImportKind.score
    @State private var showsImporter = false
    @State private var importing: ImportKind?
    @State private var preparedScore: PreparedCaptureScore?
    @AppStorage("captureScoreSound") private var playsScoreSound = false
    @AppStorage("captureBarsPerLine") private var barsPerLine = 4
    @AppStorage("captureMetronomeBPM") private var metronomeBPM = 120
    @AppStorage("captureMetronomeEnabled") private var metronomeEnabled = false
    @AppStorage("captureCountInBars") private var savedCountInBars = 1
    @AppStorage("captureBeatsPerBar") private var beatsPerBar = 4
    @AppStorage("captureBeatUnit") private var beatUnit = 4
    @AppStorage("captureBackingEnabled") private var backingEnabled = true
    @AppStorage("captureBackingVolume") private var backingVolume = 0.65
    @AppStorage("captureScoreVolume") private var scoreVolume = 0.5
    @AppStorage("captureClickVolume") private var clickVolume = 0.7
    @State private var monitorVolume = 0.5
    @AppStorage("captureBackingSourceStart") private var backingSourceStart = 0.0
    @StateObject private var backing = BackingTrackStore()

    // Older versions stored 0, 1, 2 or 4 bars. Every enabled choice now plays one bar.
    private var countInEnabled: Bool { savedCountInBars > 0 }

    private enum SourceChoice: String, CaseIterable, Identifiable {
        case microphone = "麦克风测试"
        case usb = "USB 声卡"
        var id: String { rawValue }
        var captureSource: CaptureAudioSource { self == .usb ? .usb : .builtInMicrophone }
    }

    var body: some View {
        HStack(spacing: 10) {
            VStack(spacing: 8) {
                if recordingMode == .video { cameraPanel }
                else { audioOnlyPanel.frame(maxHeight: score == nil ? .infinity : 54) }
                ZStack {
                    RoundedRectangle(cornerRadius: 16)
                        .fill(CapturePalette.panel)
                        .accessibilityHidden(true)
                    if let score {
                        scorePanel(score)
                    } else {
                        Button { selectFile(.score) } label: {
                            Label("选择 Guitar Pro 谱面", systemImage: "music.note.list")
                                .font(.subheadline.weight(.medium))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(CapturePalette.secondaryText)
                        .disabled(isBusy)
                        .accessibilityIdentifier("capture.emptyScore")
                    }
                }
                .frame(height: score == nil ? 62 : (recordingMode == .video ? 224 : nil))
                .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(CapturePalette.border).allowsHitTesting(false) }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("capture.scoreStrip")
            }
            controlPanel
                .frame(width: 312)
        }
        .padding(12)
        .background(CapturePalette.canvas)
        .tint(CapturePalette.accent)
        .onAppear {
            let library = library
            if score == nil {
                do { score = try lastScore.load() }
                catch { library.errorMessage = "上次的谱面无法恢复，请重新选择谱子。" }
            }
            let starting = $isStartingRecording
            capture.onRecordingFinished = { [weak library] result in
                library?.finishRecording(result)
                starting.wrappedValue = false
            }
            if !showsLibrary && !showsAudioDiagnostics && isIdle { preparePreview() }
        }
        .onChange(of: selectedSource) { _, _ in preparePreview() }
        .onChange(of: cameraChoice) { _, _ in preparePreview() }
        .onChange(of: library.pendingReview, initial: true) { _, review in
            guard let review else { reviewToShow = nil; return }
            capture.stopPreview {
                if library.pendingReview?.id == review.id { reviewToShow = review }
            }
        }
        .onChange(of: backingVolume) { _, _ in updateMonitorMix() }
        .onChange(of: clickVolume) { _, _ in updateMonitorMix() }
        .onChange(of: capture.phase) { _, phase in
            if phase != .ready { isStartingRecording = false }
            if phase == .failed { lastAudioIssue = capture.statusMessage }
        }
        .onChange(of: metronomeEnabled) { _, _ in
            capture.setPlaybackEnabled(metronome: metronomeEnabled, scoreAudio: playsScoreSound)
        }
        .onChange(of: playsScoreSound) { _, _ in
            capture.setPlaybackEnabled(metronome: metronomeEnabled, scoreAudio: playsScoreSound)
        }
        .onChange(of: scoreState) { _, state in
            if state == .ready, rememberWhenReady, let score {
                do {
                    try lastScore.save(score)
                    rememberWhenReady = false
                } catch {
                    library.errorMessage = "谱面已加载，但无法记住本次选择：\(error.localizedDescription)"
                }
            }
            if case .failed(let message) = state, isRecording || isCountingIn {
                capture.stopRecording()
                library.errorMessage = "谱面已中断，本次录制已停止：\(message)"
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                capture.stopPreview()
            } else if phase == .active && isIdle && !showsLibrary && !showsAudioDiagnostics {
                preparePreview()
            }
        }
        .sheet(item: $reviewToShow, onDismiss: preparePreview) { review in
            RecordingReviewView(library: library, review: review)
        }
        .sheet(isPresented: $showsLibrary, onDismiss: preparePreview) {
            RecordingLibraryView(library: library)
        }
        .sheet(isPresented: $showsAudioDiagnostics) {
            AudioDiagnosticsView(capture: capture, manuallyReleased: $audioManuallyReleased,
                                 lastIssue: $lastAudioIssue, canRedetect: !isBusy,
                                 canRelease: !isRecording && !isCountingIn && !isFinishing && !isStartingRecording,
                                 redetect: redetectAudio, release: releaseAudio)
        }
        .fileImporter(isPresented: $showsImporter,
                      allowedContentTypes: importKind == .score ? [.data] : [.audio],
                      onCompletion: importFile)
        .alert("录制提示", isPresented: Binding(
            get: { library.errorMessage != nil },
            set: { if !$0 { library.errorMessage = nil } }
        )) {
            Button("知道了") { library.errorMessage = nil }
        } message: {
            Text(library.errorMessage ?? "")
        }
    }

    private var audioOnlyPanel: some View {
        HStack(spacing: 12) {
            Image(systemName: "waveform").font(.title).foregroundStyle(CapturePalette.accent)
            Text("仅录音").font(.headline)
            Spacer()
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CapturePalette.panel, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityIdentifier("capture.audioOnly")
    }

    private var cameraPanel: some View {
        ZStack {
            CameraPreview(session: capture.session, freezesOrientation: isRecording || isCountingIn || isFinishing) {
                capture.setOrientation($0)
            }
            if hasFailed || isIdle {
                Image(systemName: "video.slash")
                    .font(.system(size: 34, weight: .light))
                    .foregroundStyle(CapturePalette.secondaryText)
                    .accessibilityLabel("预览已暂停")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(CapturePalette.border).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("capture.preview")
    }

    private var previewIssue: String {
        if capture.statusMessage == CaptureService.missingUSBMessage { return "请连接 USB 声卡" }
        #if targetEnvironment(simulator)
        if capture.statusMessage.hasPrefix("摄像头不可用") { return "模拟器无法使用摄像头，可在 iPad 上开始录制。" }
        #endif
        return capture.statusMessage
    }

    private var controlPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                ErrorReportButton {
                    AudioDiagnostics.shared.reportSnapshot(page: .recording, phase: capture.phase,
                        source: selectedSource.captureSource, mode: recordingMode, monitor: capture.monitorMode)
                        + "\n设置页 \(settingsTab.title) · 谱面 \(score == nil ? "无" : "有") · 预备拍 \(countInEnabled ? "开" : "关") · 节拍器 \(metronomeEnabled ? "开" : "关")"
                }
                Spacer()
                Button { showsAudioDiagnostics = true } label: {
                    Image(systemName: "waveform.path.ecg").frame(width: 44, height: 44)
                }
                .accessibilityLabel("音频诊断")
                .accessibilityIdentifier("capture.audioDiagnostics")
                Button {
                    capture.stopPreview {
                        library.refresh()
                        showsLibrary = true
                    }
                } label: {
                    Label("录制列表 · \(library.recordings.count)", systemImage: "rectangle.stack")
                        .font(.subheadline.weight(.medium))
                        .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .foregroundStyle(CapturePalette.accent)
                .disabled(isBusy)
                .accessibilityIdentifier("capture.library")
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 7) {
                    Circle().fill(statusColor).frame(width: 8, height: 8)
                    Text(statusTitle).font(.subheadline.weight(.semibold))
                        .accessibilityIdentifier("capture.status")
                }
                if let inputStatus {
                    Label(inputStatus, systemImage: capture.isUSBInput ? "cable.connector" : "mic")
                        .font(.footnote)
                        .foregroundStyle(CapturePalette.secondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(Text(inputStatus))
                        .accessibilityIdentifier("capture.inputStatus")
                }
                if hasFailed || isIdle {
                    HStack {
                        Button("重新检测", action: redetectAudio)
                            .accessibilityIdentifier("capture.redetectAudio")
                        if hasFailed && capture.statusMessage.contains("系统设置") {
                            Button("系统设置") {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                }
                if selectedSource == .usb {
                    USBInputMeterView(meter: capture.usbInputMeter)
                        .padding(.top, 3)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CapturePalette.raised, in: RoundedRectangle(cornerRadius: 8))

            HStack(spacing: 2) {
                ForEach(SettingsTab.allCases, id: \.self) { tab in
                    choice(tab.title, selected: settingsTab == tab) { settingsTab = tab }
                        .accessibilityIdentifier("capture.tab.\(tab.rawValue)")
                }
            }
            .padding(2)
            .background(CapturePalette.canvas, in: RoundedRectangle(cornerRadius: 9))
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch settingsTab {
                    case .source: sourceSettings
                    case .media:
                        HStack(spacing: 8) { importControl(.score); importControl(.backing) }
                        scoreSettings
                        backingSettings
                    case .timing: timingSettings
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 2)
            }
            .id(settingsTab)

            Divider().overlay(CapturePalette.border)
            recordButton
        }
        .padding(14)
        .frame(maxHeight: .infinity)
        .background(CapturePalette.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay { RoundedRectangle(cornerRadius: 16).strokeBorder(CapturePalette.border).allowsHitTesting(false) }
    }

    private var statusColor: Color {
        if hasFailed { return .orange }
        if isRecording { return .red }
        return CapturePalette.accent
    }

    private var statusTitle: String {
        if isCountingIn { return "预备拍" }
        if isRecording { return "正在录制" }
        if isFinishing { return "正在整理录制" }
        if hasFailed { return previewIssue }
        if isIdle { return audioManuallyReleased ? "已手动暂停预览" : "等待准备" }
        if isPreparing { return capture.statusMessage }
        if importing != nil { return "正在导入文件" }
        if canRecord && score != nil && !canStartRecording { return "谱面尚未就绪" }
        return capture.statusMessage
    }

    private var inputStatus: String? {
        !hasFailed && hasPreview && !capture.inputName.isEmpty ? capture.inputName : nil
    }

    private func selectFile(_ kind: ImportKind) {
        importKind = kind
        showsImporter = true
    }

    private func importControl(_ kind: ImportKind) -> some View {
        let isScore = kind == .score
        let filename = isScore ? score?.filename : backing.selected?.displayName
        let title = isScore ? (filename == nil ? "导入谱面" : "更换谱面") : (filename == nil ? "导入伴奏" : "更换伴奏")
        return Button { selectFile(kind) } label: {
            Label(title, systemImage: isScore ? "music.note.list" : "waveform")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(CapturePalette.raised, in: RoundedRectangle(cornerRadius: 8))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .accessibilityIdentifier(isScore ? "capture.importScore" : "capture.importBacking")
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.primary : CapturePalette.secondaryText)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(selected ? CapturePalette.raised : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var sourceSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("录制输入").font(.subheadline.weight(.semibold))
            HStack(spacing: 4) {
                ForEach(SourceChoice.allCases) { source in
                    choice(source.rawValue, selected: selectedSource == source) { selectedSource = source }
                }
            }
            .disabled(isBusy)
            if selectedSource == .usb {
                usbMonitorSettings
            }
            Text("摄像头").font(.subheadline.weight(.semibold)).padding(.top, 4)
            HStack(spacing: 4) {
                ForEach(CameraChoice.allCases, id: \.self) { camera in
                    choice(camera.rawValue, selected: cameraChoice == camera) { cameraChoice = camera }
                }
            }
            .disabled(isBusy)
        }
    }

    private var usbMonitorSettings: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("吉他监听").font(.subheadline.weight(.semibold))
            HStack(spacing: 3) {
                ForEach(USBMonitorMode.allCases, id: \.self) { mode in
                    choice(mode.rawValue, selected: capture.monitorMode == mode) { capture.setMonitorMode(mode) }
                }
            }
            .disabled(!(canRecord || isRecording || isCountingIn) || isStartingRecording)
            if capture.monitorMode == .software {
                Text("返听音量 \(Int((monitorVolume * 100).rounded()))%").monospacedDigit()
                Slider(value: $monitorVolume, in: 0...1)
                    .frame(minHeight: 44)
                    .accessibilityLabel("吉他返听音量")
                    .onChange(of: monitorVolume) { _, value in capture.setMonitorGain(Float(value)) }
            }
            if !capture.monitorMessage.isEmpty {
                Text(capture.monitorMessage).font(.footnote).foregroundStyle(CapturePalette.secondaryText)
            }
        }
    }

    private var recordButton: some View {
        let enabled = !isStartingRecording && (canStartRecording || isRecording || isCountingIn)
        let color = isRecording ? Color(red: 1, green: 0.47, blue: 0.48) : isCountingIn ? .orange : CapturePalette.accent
        return Button(action: toggleRecording) {
            HStack(spacing: 10) {
                if isFinishing { ProgressView().tint(CapturePalette.secondaryText) }
                else { Image(systemName: isRecording || isCountingIn ? "stop.fill" : "record.circle") }
                Text(isFinishing ? "正在整理…" : (isCountingIn ? "取消预备拍" : (isRecording ? "停止录制" : "开始录制")))
                    .fontWeight(.semibold)
                if isRecording {
                    Text(formattedDuration(capture.elapsedSeconds)).monospacedDigit()
                } else if isCountingIn, let beat = capture.countInBeat {
                    Text("第 \(beat) 拍").monospacedDigit()
                }
            }
            .foregroundStyle(enabled ? Color.black : CapturePalette.secondaryText)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(enabled ? color : CapturePalette.raised, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier("capture.record")
    }

    private var scoreSettings: some View {
        Group {
            if let score {
                Text("谱面").font(.subheadline.weight(.semibold))
                Text(score.filename)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Stepper("每行约 \(barsPerLine) 小节", value: $barsPerLine, in: 1...8)
                    .monospacedDigit()
                    .disabled(isBusy)
                Toggle("播放谱音（仅监听）", isOn: $playsScoreSound)
                    .disabled(isBusy)
                if playsScoreSound {
                    volumeControl("谱音监听", value: $scoreVolume)
                }
                Button("移除谱面") {
                    do {
                        try lastScore.clear()
                        rememberWhenReady = false
                        self.score = nil
                        preparedScore = nil
                    } catch {
                        library.errorMessage = "无法移除上次的谱面：\(error.localizedDescription)"
                    }
                }
                    .frame(minHeight: 44)
                    .disabled(isBusy)
            }
        }
    }

    private func scorePanel(_ score: CaptureScore) -> some View {
        CaptureScoreView(score: score, barsPerLine: barsPerLine,
                         playbackSeconds: capture.playbackSeconds, isPlaying: isRecording,
                         state: $scoreState, prepared: $preparedScore)
            .id(score.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                switch scoreState {
                case .loading:
                    ProgressView("正在准备谱面…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                case .failed(let message):
                    Text("无法播放谱子 · \(message)")
                        .font(.callout)
                        .padding(8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.regularMaterial)
                case .ready:
                    EmptyView()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 16))
    }

    private var metronomeControls: some View {
        Toggle(isOn: $metronomeEnabled) {
            Label("录制节拍器", systemImage: "metronome").font(.subheadline.weight(.semibold))
        }
        .frame(minHeight: 44)
        .disabled(isStartingRecording || isFinishing || isCountingIn)
        .accessibilityIdentifier("capture.metronome")
    }

    private var backingSettings: some View {
        Group {
            if let selected = backing.selected {
                Text("伴奏").font(.subheadline.weight(.semibold))
                Text("\(selected.displayName) · \(formattedDuration(selected.duration))")
                    .font(.footnote).lineLimit(2)
                Toggle("播放并录入成品", isOn: $backingEnabled).disabled(isBusy)
                if backingEnabled {
                    volumeControl("伴奏监听", value: $backingVolume, maximum: 2)
                    HStack {
                        Text("文件起点（秒）").font(.footnote)
                        TextField("0", value: $backingSourceStart, format: .number.precision(.fractionLength(0...2)))
                            .keyboardType(.decimalPad).textFieldStyle(.roundedBorder)
                            .disabled(isBusy)
                    }
                    if score != nil {
                        Text("文件起点应对齐谱面第一拍。")
                            .font(.footnote).foregroundStyle(CapturePalette.secondaryText)
                    }
                }
                Button("移除伴奏") {
                    do { try backing.removeSelection(); backingSourceStart = 0 }
                    catch { library.errorMessage = error.localizedDescription }
                }.disabled(isBusy)
            }
        }
    }

    private var timingSettings: some View {
        VStack(alignment: .leading, spacing: 10) {
            metronomeControls
            Toggle("预备拍 · 一小节", isOn: Binding(get: { countInEnabled }, set: {
                savedCountInBars = $0 ? 1 : 0
            }))
            .frame(minHeight: 44)
            .disabled(isBusy)
            .accessibilityIdentifier("capture.countIn")
            if score == nil {
                TempoControl(bpm: $metronomeBPM).disabled(isBusy)
                Stepper("每小节 \(beatsPerBar) 拍", value: $beatsPerBar, in: 1...12).disabled(isBusy)
                Picker("以几分音符为一拍", selection: $beatUnit) {
                    ForEach([2, 4, 8, 16], id: \.self) { Text("\($0) 分音符").tag($0) }
                }.disabled(isBusy)
            } else if let preparedScore {
                Text("跟随谱内节奏 · 起始 \(preparedScore.bpm, specifier: "%.0f") BPM · \(preparedScore.beatsPerBar)/\(preparedScore.beatUnit)")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if countInEnabled || metronomeEnabled {
                volumeControl("预备拍／节拍监听", value: $clickVolume, maximum: 2)
            }
        }
    }

    private func volumeControl(_ title: String, value: Binding<Double>, maximum: Double = 1) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(title) · \(Int(value.wrappedValue * 100))%")
                .font(.footnote).monospacedDigit()
            Slider(value: value, in: 0...maximum).frame(minHeight: 44)
                .accessibilityLabel(title)
                .disabled(maximum == 1 && isBusy)
        }
    }

    private func importFile(_ result: Result<URL, Error>) {
        guard importing == nil, !isStartingRecording, !isCountingIn, !isRecording, !isFinishing else { return }
        let kind = importKind
        importing = kind
        Task {
            defer {
                importing = nil
                if scenePhase == .active && isIdle && !showsLibrary { preparePreview() }
            }
            do {
                let url = try result.get()
                switch kind {
                case .backing:
                    try await backing.importTrack(from: url)
                    backingSourceStart = 0
                    backingEnabled = true
                case .score:
                    let imported = try await CaptureScore.read(from: url)
                    preparedScore = nil
                    scoreState = .loading
                    rememberWhenReady = true
                    score = imported
                }
                settingsTab = .media
            } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError {
                return
            } catch {
                let name = kind == .score ? "谱子" : "伴奏"
                AudioDiagnostics.shared.record("ui.import.failed", error: error)
                library.errorMessage = "无法导入\(name)：\(error.localizedDescription)"
            }
        }
    }

    private func preparePreview() {
        guard scenePhase == .active, library.pendingReview == nil, !showsLibrary,
              !isBusy, !audioManuallyReleased else { return }
        capture.startPreview(source: selectedSource.captureSource, camera: cameraChoice == .front ? .front : .back,
                             mode: recordingMode)
    }

    private func updateMonitorMix() {
        capture.setMonitorMix(backing: Float(backingVolume), click: Float(clickVolume))
    }

    private func redetectAudio() {
        guard !isBusy else { return }
        audioManuallyReleased = false
        AudioDiagnostics.shared.record("ui redetect requested source=\(selectedSource.rawValue)")
        preparePreview()
    }

    private func releaseAudio() {
        guard !isRecording, !isCountingIn, !isFinishing, !isStartingRecording else { return }
        if hasFailed { lastAudioIssue = capture.statusMessage }
        audioManuallyReleased = true
        AudioDiagnostics.shared.record("ui manual release requested")
        capture.stopPreview()
    }

    private func toggleRecording() {
        guard !isStartingRecording else { return }
        if isRecording || isCountingIn {
            capture.stopRecording()
        } else if canStartRecording {
            isStartingRecording = true
            do {
                var plan = RecordingPlaybackPlan()
                if backingEnabled, let selected = backing.selected {
                    guard backingSourceStart.isFinite, backingSourceStart >= 0, backingSourceStart < selected.duration else {
                        throw CaptureError.message("伴奏起点必须在音频时长之内。")
                    }
                    plan.backingURL = backing.selectedURL
                    plan.backingDisplayName = selected.displayName
                    plan.backingSourceStartSeconds = backingSourceStart
                }
                plan.bpm = preparedScore?.bpm ?? Double(metronomeBPM)
                plan.beatsPerBar = preparedScore?.beatsPerBar ?? beatsPerBar
                plan.beatUnit = preparedScore?.beatUnit ?? beatUnit
                plan.scoreCountInBoundaries = preparedScore?.countInBoundaries
                plan.countInEnabled = countInEnabled
                plan.metronomeEnabled = metronomeEnabled
                plan.scoreAudioEnabled = playsScoreSound
                plan.scoreAudioURL = preparedScore?.scoreAudioURL
                plan.scoreClickURL = preparedScore?.clickURL
                plan.scoreOverlayURL = preparedScore?.overlayDirectory
                plan.backingVolume = Float(backingVolume)
                plan.scoreVolume = Float(scoreVolume)
                plan.clickVolume = Float(clickVolume)
                try plan.validate()
                let directory = try library.createRecordingDirectory(inputName: capture.inputName, isUSBInput: capture.isUSBInput)
                capture.startRecording(in: directory, plan: plan)
            } catch {
                isStartingRecording = false
                AudioDiagnostics.shared.record("ui.createRecording.failed", error: error)
                library.errorMessage = "无法创建录制：\(error.localizedDescription)"
            }
        }
    }

    private var isRecording: Bool { if case .recording = capture.phase { return true }; return false }
    private var isCountingIn: Bool { if case .countingIn = capture.phase { return true }; return false }
    private var isFinishing: Bool { if case .finishing = capture.phase { return true }; return false }
    private var isPreparing: Bool { if case .preparing = capture.phase { return true }; return false }
    private var isIdle: Bool { if case .idle = capture.phase { return true }; return false }
    private var hasFailed: Bool { if case .failed = capture.phase { return true }; return false }
    private var canRecord: Bool { if case .ready = capture.phase { return true }; return false }
    private var canStartRecording: Bool {
        canRecord && library.pendingReview == nil && importing == nil && (score == nil || (scoreState == .ready && preparedScore?.barsPerLine == barsPerLine))
    }
    private var isBusy: Bool { isRecording || isCountingIn || isFinishing || isPreparing || isStartingRecording || importing != nil }
    private var hasPreview: Bool { canRecord || isCountingIn || isRecording || isFinishing }
}

func formattedDuration(_ seconds: Double) -> String {
    let total = seconds.isFinite ? max(0, Int(seconds.rounded(.down))) : 0
    return String(format: "%02d:%02d", total / 60, total % 60)
}

private struct TempoControl: View {
    @Binding var bpm: Int
    @State private var showingPad = false
    @State private var digits = ""
    private let range = RecordingMetronome.tempoRange

    var body: some View {
        HStack {
            Button("\(bpm) BPM") {
                digits = ""
                showingPad = true
            }
            .font(.headline.monospacedDigit())
            .buttonStyle(.bordered)
            .accessibilityIdentifier("capture.tempo")
            .popover(isPresented: $showingPad) { pad }
            Spacer()
            Stepper("调节速度", value: $bpm, in: range).labelsHidden()
        }
    }

    private var pad: some View {
        let value = Int(digits)
        return VStack(spacing: 10) {
            Text("\(digits.isEmpty ? String(bpm) : digits) BPM")
                .font(.title.monospacedDigit())
                .foregroundStyle(digits.isEmpty ? .secondary : .primary)
            Text("请输入 \(range.lowerBound)–\(range.upperBound) BPM")
                .font(.footnote)
            Grid(horizontalSpacing: 8, verticalSpacing: 8) {
                ForEach(0..<3) { row in
                    GridRow {
                        ForEach(1...3, id: \.self) { column in
                            digit(row * 3 + column)
                        }
                    }
                }
                GridRow {
                    Button { digits = "" } label: { Text("清空").frame(width: 48, height: 36) }
                    digit(0)
                    Button { if !digits.isEmpty { digits.removeLast() } } label: {
                        Image(systemName: "delete.left").frame(width: 48, height: 36)
                    }
                    .accessibilityLabel("退格")
                }
            }
            .buttonStyle(.bordered)
            Button("确定") {
                guard let value, range.contains(value) else { return }
                bpm = value
                showingPad = false
            }
            .buttonStyle(.borderedProminent)
            .disabled(!range.contains(value ?? 0))
            .accessibilityIdentifier("capture.tempo.confirm")
        }
        .padding()
    }

    private func digit(_ number: Int) -> some View {
        Button { digits += String(number) } label: {
            Text(String(number)).font(.title3).frame(width: 48, height: 36)
        }
        .disabled(digits.count >= 3 || (digits.isEmpty && number == 0))
        .accessibilityIdentifier("capture.tempo.\(number)")
    }
}
