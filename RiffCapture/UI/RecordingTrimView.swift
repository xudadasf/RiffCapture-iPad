import AVKit
import Combine
import SwiftUI

@MainActor
struct RecordingTrimView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var audio = PreviewAudioSession()
    @State private var isVisible = false
    @State private var tool: RecordingEditorTool = .clip
    @State private var expandedAt: Double?
    @State private var showingScoreStyle = false
    @State private var originalVisibleBars = 4
    @State private var scoreHeightScale: CGFloat = 1
    @State private var player = AVPlayer()
    @State private var isPlaying = false
    @State private var undoStack: [RecordingTimeline] = []
    @State private var redoStack: [RecordingTimeline] = []
    @State private var edit = RecordingEdit()
    @State private var canRemix = false
    @State private var selectedAudio: RecordingTrack = .guitar
    @State private var previewComposition: RecordingComposition?
    @State private var hasScoreOverlay = false
    @State private var hasRecordedScore = false
    @State private var importedScore: PreparedEditScore?
    @State private var displayedScore: PreparedEditScore?
    @State private var isReady = false
    @State private var isPreparingPreview = false
    @State private var isExporting = false
    @State private var errorMessage: String?
    @State private var notice: String?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewGeneration = UUID()
    @State private var exportTask: Task<Void, Never>?
    @State private var playhead = 0.0
    private struct SeekRequest: Equatable {
        let seconds: Double
        let exact: Bool
    }

    @State private var pendingSeek: SeekRequest?
    @State private var seekingItem: AVPlayerItem?
    @State private var timeObserver: Any?
    @State private var previewSettings: RecordingEdit?
    @State private var scoreViewport: CGSize?
    @State private var previewLayout = ScoreOverlayPreviewLayout(.init())
    @State private var scoreSelected = false
    let recording: RecordingEntry
    private var expandedPreview: Bool { expandedAt != nil }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !expandedPreview { editorHeader }
                if recording.mode == .video { preview }
                transport
                if let notice, !expandedPreview {
                    Label(notice, systemImage: "info.circle")
                        .font(.footnote).foregroundStyle(CapturePalette.secondaryText)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                }
                if let timeline = edit.timeline {
                    RecordingTimelineView(timeline: timeline, linked: $edit.linkedEditing, playhead: expandedAt ?? playhead,
                        inputTrackName: inputTrackName, sourceVideoURL: canRemix ? recording.videoURL : recording.outputURL,
                        showsClipActions: tool == .clip, showsAudioControls: tool == .audio, audioTrack: selectedAudio,
                        selectAudio: { selectedAudio = $0 }, showVolume: { selectedAudio = $0; tool = .audio },
                        seek: { seek(to: $0) }, scrub: { seek(to: $0, exact: false) },
                        apply: applyTimeline, report: { errorMessage = $0 })
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(height: expandedPreview ? 0 : nil, alignment: .top)
                        .clipped()
                        .opacity(expandedPreview ? 0 : 1)
                        .accessibilityHidden(expandedPreview)
                        .allowsHitTesting(!expandedPreview && !isExporting)
                }
                if !expandedPreview {
                    if recording.mode == .audioOnly {
                        if isPreparingPreview { ProgressView("正在准备试听…") }
                        else if isReady && previewSettings == nil {
                            Button("重试试听") { rebuildPreview(debounce: false) }
                        }
                        Spacer(minLength: 0)
                    }
                    if tool == .score { scoreTools }
                    if tool == .audio { audioTools }
                    Divider()
                    HStack(spacing: 12) {
                        ForEach(RecordingEditorTool.allCases.filter { recording.mode == .video || $0 != .score }, id: \.self) { option in
                            Button {
                                tool = option
                                scoreSelected = option == .score && edit.scoreOverlayEnabled
                            } label: {
                                Label(option.title, systemImage: option.icon)
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 18)
                                    .frame(minHeight: 44)
                                    .foregroundStyle(option == tool ? CapturePalette.accent : CapturePalette.secondaryText)
                                    .background(option == tool ? CapturePalette.raised : .clear, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(option == tool ? .isSelected : [])
                            .accessibilityIdentifier("editor.\(option.rawValue).tab")
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 3)
                    .disabled(!isReady || isExporting)
                }
            }
            .padding(.horizontal, 10)
            .background(CapturePalette.canvas)
            .tint(CapturePalette.accent)
            .toolbar(.hidden, for: .navigationBar)
        }
        .interactiveDismissDisabled(isExporting)
        .onReceive(player.publisher(for: \.timeControlStatus).receive(on: DispatchQueue.main)) { _ in
            isPlaying = player.timeControlStatus != .paused
            audio.endIfPaused()
        }
        .onAppear {
            isVisible = true
        }
        .task { await prepareEditor() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                previewTask?.cancel()
                previewGeneration = UUID()
                isPreparingPreview = false
                audio.end()
            } else if phase == .active && isVisible {
                if isReady { rebuildPreview(debounce: false) }
            }
        }
        .onChange(of: edit) { _, settings in
            guard isReady else { return }
            guard let prior = previewSettings else { rebuildPreview(); return }
            if settings.requiresNewComposition(comparedWith: prior) {
                rebuildPreview()
            } else {
                if settings.guitarGain != prior.guitarGain || settings.backingGain != prior.backingGain
                    || settings.metronomeGain != prior.metronomeGain {
                    player.currentItem?.audioMix = previewComposition?.audioMix(for: settings)
                }
                previewSettings = settings
            }
        }
        .onDisappear {
            isVisible = false
            previewGeneration = UUID()
            audio.end()
            if let timeObserver { player.removeTimeObserver(timeObserver) }
            timeObserver = nil
            previewTask?.cancel()
            exportTask?.cancel()
        }
        .alert("编辑提示", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("知道了") {
                errorMessage = nil
                if !isReady { dismiss() }
            }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var inputTrackName: String {
        canRemix ? "演奏" : "原片混音"
    }

    private func applyTimeline(_ updated: RecordingTimeline) {
        guard let current = edit.timeline, current != updated else { return }
        undoStack.append(current)
        redoStack.removeAll()
        edit.timeline = updated
    }

    private var editorHeader: some View {
        HStack {
            Button {
                if isExporting { exportTask?.cancel() }
                else { dismiss() }
            } label: {
                Text(isExporting ? "取消导出" : "关闭")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            Spacer()
            ErrorReportButton {
                AudioDiagnostics.shared.reportSnapshot(page: .editor, mode: recording.mode)
                    + "\n工具 \(tool.title) · 位置 \(Self.time(playhead)) · 导出中 \(isExporting ? "是" : "否")"
            }
            Button(action: export) {
                Text(isExporting ? "正在导出…" : "导出")
                    .frame(minWidth: 44, minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(CapturePalette.canvas)
            .accessibilityLabel(isExporting ? "正在导出" : "保存编辑版")
            .accessibilityIdentifier("editor.export")
            .disabled(!isReady || isPreparingPreview || isExporting || previewSettings == nil)
        }
        .overlay { Text("编辑与导出").font(.headline).accessibilityAddTraits(.isHeader) }
        .padding(.horizontal, 8)
    }

    private var preview: some View {
        ZStack {
            RecordingEditorPlayer(player: player, viewport: edit.scoreOverlayEnabled ? scoreViewport : nil, heightScale: scoreHeightScale,
                placement: edit.scoreOverlayLayout, liveLayout: previewLayout,
                selected: Binding(get: { scoreSelected }, set: { selected in
                    scoreSelected = selected
                    if selected && !expandedPreview { tool = .score }
                }), showScore: edit.timeline?.videoSourceTime(at: playhead) != nil,
                commit: { edit.scoreOverlayLayout = $0 })
                .allowsHitTesting(isReady && !isPreparingPreview && !isExporting)
            if isPreparingPreview || (!isReady && errorMessage == nil) {
                ProgressView("正在准备预览…")
                    .padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            } else if previewSettings == nil && isReady {
                Button("重试预览", systemImage: "arrow.clockwise") { rebuildPreview(debounce: false) }
                    .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.black)
    }

    private var transport: some View {
        HStack(spacing: 8) {
            Text("\(Self.time(playhead)) / \(Self.time(edit.timeline?.duration ?? 0))")
                .font(.subheadline.monospacedDigit()).foregroundStyle(CapturePalette.secondaryText)
                .accessibilityIdentifier("timeline.time")
            if expandedPreview && hasScoreOverlay {
                densityControl.disabled(!edit.scoreOverlayEnabled)
                Button { edit.scoreOverlayEnabled.toggle() } label: {
                    Image(systemName: edit.scoreOverlayEnabled ? "eye" : "eye.slash")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(edit.scoreOverlayEnabled ? "隐藏谱面" : "显示谱面")
                .accessibilityIdentifier("editor.preview.toggleScore")
            }
            Spacer()
            Button {
                guard let previous = undoStack.popLast(), let current = edit.timeline else { return }
                redoStack.append(current)
                edit.timeline = previous
            } label: {
                Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("撤销片段编辑")
            .accessibilityIdentifier("timeline.undo")
            .disabled(undoStack.isEmpty || isExporting)
            Button {
                guard let next = redoStack.popLast(), let current = edit.timeline else { return }
                undoStack.append(current)
                edit.timeline = next
            } label: {
                Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("重做片段编辑")
            .accessibilityIdentifier("timeline.redo")
            .disabled(redoStack.isEmpty || isExporting)
            if recording.mode == .video {
                Button {
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { expandedAt = expandedPreview ? nil : playhead }
                } label: {
                    Image(systemName: expandedPreview ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(expandedPreview ? "收起预览" : "放大预览")
                .accessibilityIdentifier("editor.preview.expand")
                .disabled(!isReady || isExporting)
            }
        }
        .overlay {
            Button {
                if player.timeControlStatus != .paused {
                    player.pause()
                    audio.end()
                }
                else {
                    scoreSelected = false
                    if let length = edit.timeline?.duration, playhead >= length - 0.02 { seek(to: 0) }
                    do {
                        try audio.begin(player: player)
                        try audio.play()
                    }
                    catch { errorMessage = error.localizedDescription }
                }
            } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel(isPlaying ? "暂停预览" : "从游标播放")
            .accessibilityIdentifier("timeline.play")
            .disabled(!isReady || isPreparingPreview || isExporting || previewSettings == nil || audio.captureInUse)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
    }

    private var densityControl: some View {
        RecordingScoreBarControl(value: edit.scoreVisibleBars ?? originalVisibleBars) { edit.scoreVisibleBars = $0 }
    }

    private var scoreTools: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 18) {
                if hasScoreOverlay {
                    densityControl
                    Toggle("叠加滚动谱面", isOn: $edit.scoreOverlayEnabled)
                        .fixedSize()
                    Button("样式", systemImage: "slider.horizontal.3") { showingScoreStyle = true }
                        .accessibilityIdentifier("editor.score.style")
                        .popover(isPresented: $showingScoreStyle) {
                            RecordingEditorScoreStyle(edit: $edit) {
                                player.pause()
                                edit.scoreOverlayLayout.centerX = 0.5
                                edit.scoreOverlayLayout.centerY = nil
                                scoreSelected = true
                            }
                        }
                }
                RecordingEditScorePicker(currentName: edit.importedScore?.filename, hasRecordedScore: hasRecordedScore,
                    useScore: { score in
                        importedScore = score
                        edit.importedScore = EditScoreReference(id: score.id, filename: score.filename)
                        edit.scoreOverlayEnabled = true
                        hasScoreOverlay = true
                        scoreSelected = true
                    }, restoreRecorded: {
                        importedScore = nil
                        edit.importedScore = nil
                        hasScoreOverlay = hasRecordedScore
                        edit.scoreOverlayEnabled = hasRecordedScore
                        scoreSelected = hasRecordedScore
                    }, report: { errorMessage = $0 })
                    .frame(maxWidth: 204)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .frame(minHeight: 48)
        }
        .scrollIndicators(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .disabled(!isReady || isExporting)
    }

    private var audioTools: some View {
        let tracks = RecordingTrack.allCases.filter { kind in
            kind != .video && edit.timeline?.clips.contains(where: { $0.track == kind }) == true
        }
        let current = tracks.contains(selectedAudio) ? selectedAudio : tracks.first
        return HStack(spacing: 12) {
            if let current {
                Menu {
                    ForEach(tracks, id: \.self) { track in
                        Button(audioTitle(track)) { selectedAudio = track }
                    }
                } label: {
                    Label(audioTitle(current), systemImage: "waveform")
                        .font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                .accessibilityLabel("选择音轨")
                .accessibilityValue(audioTitle(current))
                .accessibilityIdentifier("editor.audio.track")
                switch current {
                case .guitar:
                    RecordingEditorAudioControls(title: inputTrackName, name: recording.inputName, gain: $edit.guitarGain, offset: $edit.guitarOffsetSeconds)
                case .backing:
                    RecordingEditorAudioControls(title: "伴奏", name: recording.metadata?.playback?.backingDisplayName,
                        gain: $edit.backingGain, offset: $edit.backingOffsetSeconds)
                case .metronome:
                    RecordingEditorAudioControls(title: "节拍器", gain: $edit.metronomeGain, offset: $edit.metronomeOffsetSeconds)
                case .video: EmptyView()
                }
            } else if isReady { Text("当前时间线没有音轨。").font(.subheadline) }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 48)
        .disabled(!isReady || isExporting)
    }

    private func audioTitle(_ track: RecordingTrack) -> String {
        switch track {
        case .guitar: return inputTrackName
        case .backing: return "伴奏"
        case .metronome: return "节拍器"
        case .video: return "画面"
        }
    }

    private static func time(_ seconds: Double) -> String {
        let tenths = Int((max(0, seconds) * 10).rounded())
        return String(format: "%02d:%02d.%d", tenths / 600, tenths / 10 % 60, tenths % 10)
    }

    private func prepareEditor() async {
        guard !isReady else { return }
        do {
            var original: RecordingComposition?
            if recording.hasRemixSources, let metadata = recording.metadata {
                do {
                    original = try await RecordingComposer.raw(directory: recording.directory,
                        audioOffsetSeconds: metadata.audioOffsetSeconds, playback: metadata.playback, edit: .initial(playback: metadata.playback), mode: recording.mode)
                    canRemix = true
                } catch is CancellationError { return }
                catch { canRemix = false }
            }
            if original == nil {
                guard let source = recording.outputURL else { throw CaptureError.message("没有可编辑的原始素材或 MP4。") }
                original = try await RecordingComposer.rendered(source: source, edit: RecordingEdit(), mode: recording.mode)
            }
            guard let original else { return }
            let hasAudio = !(try await original.asset.loadTracks(withMediaType: .audio)).isEmpty
            if !canRemix {
                if recording.mode == .audioOnly {
                    notice = "当前使用已保存的音频混音，各声部共用剪辑和音量。"
                } else {
                    notice = hasAudio ? "当前使用原 MP4 混音，各声部共用剪辑和音量。" : "原 MP4 没有音轨，只能编辑画面。"
                }
            }
            var defaults = RecordingEdit.initial(playback: recording.metadata?.playback)
            let recorded = recording.mode == .video && RecordingScoreOverlay.isAvailable(in: recording.directory, playback: recording.metadata?.playback)
            defaults.scoreOverlayEnabled = recorded
            if !canRemix { defaults.guitarGain = 1 }
            defaults.endSeconds = original.duration
            var restored = defaults
            let previousDirectory = recording.editedURL?.deletingLastPathComponent()
            let wouldReplaceEdit = previousDirectory?.standardizedFileURL.path == RecordingEdit.outputDirectory(in: recording.directory).standardizedFileURL.path
            if let settingsURL = previousDirectory?.appendingPathComponent("edit.json"),
               wouldReplaceEdit || FileManager.default.fileExists(atPath: settingsURL.path) {
                do {
                    restored = try JSONDecoder().decode(RecordingEdit.self, from: Data(contentsOf: settingsURL))
                    if !canRemix {
                        if let saved = restored.timeline {
                            let recovered = try saved.recoveredForMixedMP4(duration: original.duration, hasAudio: hasAudio)
                            restored.timeline = recovered
                            // Source trims are already carried by individual clips.
                            restored.startSeconds = 0
                            restored.endSeconds = original.duration
                            if let mixed = recovered.clips.first(where: { $0.track == .guitar }),
                               saved.clips.contains(where: { $0.track == .backing || $0.track == .metronome }) {
                                restored.guitarGain = 1
                                restored.guitarOffsetSeconds = 0
                                let track = saved.clips.first(where: { $0.id == mixed.id })?.track ?? .guitar
                                notice = "原片混音沿用\(track == .guitar ? "演奏" : audioTitle(track))的剪辑位置。混音音量为 100%，微调为 0。"
                            }
                        } else if let end = restored.endSeconds, end.isFinite {
                            restored.endSeconds = min(end, original.duration)
                        }
                    }
                    _ = try restored.selection(duration: original.duration)
                    try restored.timeline?.validate(sourceDuration: original.duration)
                    if restored.endSeconds == nil { restored.endSeconds = original.duration }
                } catch {
                    restored = defaults
                    notice = "无法恢复上次的剪辑设置，已打开原片供重新剪辑。点「保存编辑版」会替换上次的编辑版。"
                }
            }
            if !canRemix {
                if restored.timeline == nil {
                    restored.guitarGain = 1
                    restored.guitarOffsetSeconds = 0
                }
                restored.backingGain = defaults.backingGain
                restored.backingOffsetSeconds = 0
            }
            if restored.importedScore != nil,
               !RecordingScoreOverlay.isAvailable(in: recording.directory, playback: recording.metadata?.playback, edit: restored) {
                restored.importedScore = nil
                notice = "上次导入的谱面文件缺失，可重新选择 GP。"
            }
            let hasOverlay = recording.mode == .video && (restored.importedScore != nil || recorded)
            if !hasOverlay { restored.scoreOverlayEnabled = false }
            if hasOverlay && !restored.scoreOverlayEnabled {
                let source = RecordingScoreOverlay.sourceDirectory(in: recording.directory, edit: restored)
                originalVisibleBars = (try? RecordingScoreOverlay(directory: source).originalVisibleBars) ?? 4
            }
            let canUseOriginal = restored.timeline == nil && restored.startSeconds == 0
                && restored.endSeconds == original.duration && !restored.scoreOverlayEnabled
                && restored.guitarOffsetSeconds == 0 && restored.backingOffsetSeconds == 0 && restored.metronomeOffsetSeconds == 0
            if restored.timeline == nil {
                let selection = try restored.selection(duration: original.duration)
                restored.timeline = .initial(selection: selection, hasAudio: hasAudio,
                    hasBacking: canRemix && recording.metadata?.playback?.backingFilename != nil,
                    sourceDuration: original.duration, hasVideo: recording.mode == .video,
                    hasMetronome: canRemix && recording.metadata?.playback?.metronomeFilename != nil)
            }
            try Task.checkCancellation()
            hasScoreOverlay = hasOverlay
            hasRecordedScore = recorded
            edit = restored
            isReady = true
            timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 10), queue: .main) { _ in
                MainActor.assumeIsolated {
                    guard !isPreparingPreview, pendingSeek == nil, player.currentItem != nil else { return }
                    let seconds = player.currentTime().seconds
                    if seconds.isFinite { playhead = max(0, seconds) }
                }
            }
            if canUseOriginal {
                let item = original.playerItem()
                item.audioMix = original.audioMix(for: restored)
                previewComposition = original
                previewSettings = restored
                player.replaceCurrentItem(with: item)
            } else {
                rebuildPreview(debounce: false)
            }
        } catch is CancellationError { }
        catch {
            AudioDiagnostics.shared.record("editor.prepare.failed", error: error)
            errorMessage = error.localizedDescription
        }
    }

    private func seek(to seconds: Double, exact: Bool = true) {
        let target = min(max(0, seconds), edit.timeline?.duration ?? 0)
        player.pause()
        playhead = target
        if !isPreparingPreview, player.currentItem != nil { seekPlayer(to: target, exact: exact) }
    }

    private func seekPlayer(to target: Double, exact: Bool = true) {
        let request = SeekRequest(seconds: target, exact: exact)
        pendingSeek = request
        guard let item = player.currentItem, seekingItem !== item else { return }
        seekingItem = item
        // While decoding one frame, keep only the most recent scrub position.
        let tolerance = exact ? CMTime.zero : CMTime(seconds: 0.12, preferredTimescale: 600)
        player.seek(to: CMTime(seconds: target, preferredTimescale: 60_000),
                    toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            Task { @MainActor in
                guard player.currentItem === item, seekingItem === item else { return }
                seekingItem = nil
                if let next = pendingSeek, next != request { seekPlayer(to: next.seconds, exact: next.exact) }
                else { pendingSeek = nil }
            }
        }
    }

    private func rebuildPreview(debounce: Bool = true) {
        guard isReady, !isExporting, isVisible, scenePhase == .active else { return }
        player.pause()
        audio.end()
        previewTask?.cancel()
        let generation = UUID()
        previewGeneration = generation
        isPreparingPreview = true
        let settings = edit
        previewLayout.value = settings.scoreOverlayLayout
        previewSettings = settings
        let draftScore = importedScore
        let audioOffset = canRemix ? recording.metadata?.audioOffsetSeconds : nil
        previewTask = Task {
            do {
                if debounce { try await Task.sleep(for: .milliseconds(150)) }
                let prepared = try await TakeExporter.composition(directory: recording.directory,
                    audioOffsetSeconds: audioOffset, playback: recording.metadata?.playback, edit: settings,
                    previewLayout: previewLayout, importedDirectory: draftScore?.directory, mode: recording.mode)
                try Task.checkCancellation()
                guard isVisible, scenePhase == .active, previewGeneration == generation else { return }
                if settings.scoreOverlayEnabled {
                    let source = RecordingScoreOverlay.sourceDirectory(in: recording.directory, edit: settings,
                                                                       importedDirectory: draftScore?.directory)
                    let overlay = try RecordingScoreOverlay(directory: source)
                    originalVisibleBars = overlay.originalVisibleBars
                    scoreHeightScale = overlay.heightScale(forVisibleBars: settings.scoreVisibleBars)
                    scoreViewport = overlay.viewportSize
                } else {
                    scoreSelected = false
                    scoreViewport = nil
                }
                let item = prepared.playerItem()
                item.audioMix = prepared.audioMix(for: edit)
                previewComposition = prepared
                player.replaceCurrentItem(with: item)
                // Tile images are loaded on demand until this item is replaced.
                displayedScore = draftScore
                playhead = min(playhead, prepared.duration)
                seekPlayer(to: playhead)
                isPreparingPreview = false
            } catch is CancellationError { }
            catch {
                guard !Task.isCancelled, isVisible, scenePhase == .active, previewGeneration == generation else { return }
                AudioDiagnostics.shared.record("editor.preview.failed", error: error)
                player.replaceCurrentItem(with: nil)
                seekingItem = nil
                pendingSeek = nil
                previewComposition = nil
                previewSettings = nil
                isPreparingPreview = false
                errorMessage = error.localizedDescription
            }
        }
    }

    private func export() {
        guard isReady, !isExporting else { return }
        isExporting = true
        previewTask?.cancel()
        isPreparingPreview = false
        player.pause()
        audio.end()
        let settings = edit
        let audioOffset = canRemix ? recording.metadata?.audioOffsetSeconds : nil
        exportTask = Task {
            defer { isExporting = false; exportTask = nil }
            do {
                try await TakeExporter.saveEdit(directory: recording.directory,
                    audioOffsetSeconds: audioOffset, playback: recording.metadata?.playback, edit: settings,
                    importedDirectory: importedScore?.directory, mode: recording.mode)
                dismiss()
            } catch is CancellationError { }
            catch {
                AudioDiagnostics.shared.record("editor.export.failed", error: error)
                errorMessage = error.localizedDescription
            }
        }
    }
}
