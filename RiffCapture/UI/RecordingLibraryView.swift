import AVKit
import SwiftUI

struct RecordingLibraryView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var library: RecordingLibrary
    @State private var playback: Playback?
    @State private var trimTarget: RecordingEntry?
    @State private var deletionTarget: RecordingEntry?
    @State private var deleteError: String?

    private struct Playback: Identifiable {
        let url: URL
        var id: URL { url }
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.recordings.isEmpty {
                    ContentUnavailableView("还没有录制", systemImage: "video.badge.plus",
                        description: Text("完成一段录制后，就可以在这里回放或分享。"))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 12) {
                            ForEach(library.recordings) { recording in
                                recordingRow(recording)
                            }
                        }
                        .padding(16)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(CapturePalette.canvas)
            .navigationTitle("录制列表")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(CapturePalette.canvas, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } } }
            .sheet(item: $playback) { RecordingPlaybackView(url: $0.url) }
            .fullScreenCover(item: $trimTarget, onDismiss: library.refresh) { recording in
                RecordingTrimView(recording: recording)
            }
            .alert("删除这段录制？", isPresented: Binding(
                get: { deletionTarget != nil }, set: { if !$0 { deletionTarget = nil } }
            ), presenting: deletionTarget) { recording in
                Button("取消", role: .cancel) {}
                Button("删除", role: .destructive) {
                    do { try library.deleteRecording(id: recording.id) }
                    catch { deleteError = error.localizedDescription }
                }
            } message: { _ in
                Text("原始音视频、伴奏、MP4、裁剪版和编辑版都会从本机录制列表删除，且无法撤销。")
            }
            .alert("无法删除录制", isPresented: Binding(
                get: { deleteError != nil }, set: { if !$0 { deleteError = nil } }
            )) {
                Button("知道了") { deleteError = nil }
            } message: {
                Text(deleteError ?? "")
            }
        }
        .tint(CapturePalette.accent)
        .preferredColorScheme(.dark)
        .onAppear { library.refresh() }
    }

    private func recordingRow(_ recording: RecordingEntry) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                RecordingThumbnail(recording: recording)
                VStack(alignment: .leading, spacing: 4) {
                    Text("录制 \(recording.createdAt.formatted(date: .omitted, time: .standard))")
                        .font(.headline.monospacedDigit())
                    let day = recording.createdAt.formatted(date: .abbreviated, time: .omitted)
                    Text(recording.metadata.map { "\(day) · \(formattedDuration($0.duration))" } ?? day)
                        .foregroundStyle(CapturePalette.secondaryText)
                }
                .font(.subheadline)
                .layoutPriority(1)
                Spacer(minLength: 0)
                moreActions(for: recording)
            }
            let input = recording.isUSBInput ? "\(recording.inputName) · USB" : recording.inputName
            HStack(spacing: 7) {
                Image(systemName: recording.isUSBInput ? "cable.connector" : "mic").accessibilityHidden(true)
                Text(input)
                if !recording.isUSBInput && recording.metadata != nil {
                    Text("麦克风测试")
                }
            }
            .font(.subheadline)
            .foregroundStyle(CapturePalette.secondaryText)
            if let warning = statusWarning(for: recording) {
                Text(warning).font(.footnote).foregroundStyle(.orange)
            }
            if let warning = recording.warning {
                Text(warning).font(.footnote).foregroundStyle(.orange)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { directActions(for: recording) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 6) { directActions(for: recording) }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CapturePalette.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay { RoundedRectangle(cornerRadius: 14).strokeBorder(CapturePalette.border).allowsHitTesting(false) }
    }

    @ViewBuilder
    private func directActions(for recording: RecordingEntry) -> some View {
        if recording.outputURL != nil || recording.hasRemixSources {
            Button { trimTarget = recording } label: {
                Label("编辑与导出", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(CapturePalette.canvas)
                    .padding(.horizontal, 14).frame(minHeight: 44)
                    .background(CapturePalette.accent, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
        }
        if let url = recording.editedURL ?? recording.outputURL ?? recording.trimmedURL {
            let title = recording.editedURL != nil ? "回放编辑版" : (recording.outputURL != nil ? "回放" : "回放裁剪版")
            Button { playback = Playback(url: url) } label: {
                Label(title, systemImage: "play.fill")
                    .font(.subheadline.weight(.medium))
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .background(CapturePalette.raised, in: RoundedRectangle(cornerRadius: 9))
            }
            .buttonStyle(.plain)
        }
    }

    private func moreActions(for recording: RecordingEntry) -> some View {
        Menu {
            if let edited = recording.editedURL {
                ShareLink(item: edited) { Label("分享编辑版", systemImage: "square.and.arrow.up") }
            }
            if let output = recording.outputURL {
                if recording.editedURL != nil {
                    Button("回放原片", systemImage: "play.rectangle") { playback = Playback(url: output) }
                }
                ShareLink(item: output) { Label("分享原片 MP4", systemImage: "square.and.arrow.up") }
            }
            if let trimmed = recording.trimmedURL {
                if recording.outputURL != nil || recording.editedURL != nil {
                    Button("回放裁剪版", systemImage: "play.rectangle") { playback = Playback(url: trimmed) }
                }
                ShareLink(item: trimmed) { Label("分享裁剪版", systemImage: "square.and.arrow.up") }
            }
            if let audio = recording.audioURL {
                ShareLink(item: audio) { Label("保存原始音轨", systemImage: "waveform") }
            }
            if let video = recording.videoURL {
                ShareLink(item: video) { Label("保存原始视频", systemImage: "video") }
            }
            Divider()
            Button("删除录制", systemImage: "trash", role: .destructive) { deletionTarget = recording }
        } label: {
            Image(systemName: "ellipsis").font(.title3.weight(.semibold))
                .frame(minWidth: 44, minHeight: 44)
                .foregroundStyle(CapturePalette.secondaryText)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多录制操作")
    }

    private func statusWarning(for recording: RecordingEntry) -> String? {
        switch recording.status {
        case .complete: return nil
        case .reviewNeeded: return "找到视频，但录制信息缺失或损坏。请先回放检查，并及时分享保存。"
        case .unfinished:
            if recording.hasRemixSources { return "原片未合成，可用现有画面和音轨编辑导出。" }
            if recording.audioURL != nil || recording.videoURL != nil { return "录制未完成，可在更多操作中保存现有素材。" }
            return "录制未完成，未找到可用的原始音视频。"
        }
    }
}

private struct RecordingThumbnail: View {
    let recording: RecordingEntry
    @State private var frame: CGImage?

    var body: some View {
        let sources = [recording.videoURL, recording.outputURL, recording.editedURL, recording.trimmedURL].compactMap { $0 }
        ZStack {
            CapturePalette.raised
            if let frame {
                Image(decorative: frame, scale: 1).resizable().scaledToFit()
            } else {
                Image(systemName: recording.outputURL == nil ? "exclamationmark.triangle" : "film")
                    .font(.title3)
                    .foregroundStyle(recording.outputURL == nil ? Color.orange : CapturePalette.accent)
            }
        }
        .frame(width: 76, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
        .task(id: sources) {
            for url in sources {
                guard !Task.isCancelled else { return }
                if let first = try? await Self.firstFrame(in: url) {
                    guard !Task.isCancelled else { return }
                    frame = first
                    return
                }
            }
            if !Task.isCancelled { frame = nil }
        }
    }

    nonisolated private static func firstFrame(in url: URL) async throws -> CGImage {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let range = try await track.load(.timeRange)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 152, height: 96)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await generator.image(at: range.start).image
        } onCancel: {
            generator.cancelAllCGImageGeneration()
        }
    }
}

@MainActor
private struct RecordingPlaybackView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var player: AVPlayer
    @State private var playbackError: String?
    @State private var isVisible = false
    @StateObject private var audio = PreviewAudioSession()
    let url: URL

    init(url: URL) {
        self.url = url
        _player = State(initialValue: AVPlayer(url: url))
    }

    var body: some View {
        NavigationStack {
            VideoPlayer(player: player)
                .disabled(!audio.isActive)
                .overlay {
                    if !audio.isActive {
                        Button("播放", systemImage: "play.fill") { play() }
                            .buttonStyle(.borderedProminent)
                            .disabled(audio.captureInUse)
                    }
                }
                .navigationTitle("录制回放")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) { ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") } }
                    ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
                }
        }
        .onAppear {
            isVisible = true
            play()
        }
        .onReceive(player.publisher(for: \.timeControlStatus, options: [.new]).receive(on: DispatchQueue.main)) { _ in
            audio.endIfPaused()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { audio.end() }
        }
        .onDisappear {
            isVisible = false
            audio.end()
        }
        .alert("无法开始回放", isPresented: Binding(
            get: { playbackError != nil },
            set: { if !$0 { playbackError = nil } }
        )) {
            Button("知道了") { playbackError = nil }
        } message: {
            Text(playbackError ?? "")
        }
    }

    private func play() {
        guard isVisible, scenePhase == .active else { return }
        do {
            try audio.begin(player: player)
            if let duration = player.currentItem?.duration, duration.isNumeric, player.currentTime() >= duration {
                player.seek(to: .zero)
            }
            try audio.play()
        } catch {
            playbackError = error.localizedDescription
        }
    }
}
