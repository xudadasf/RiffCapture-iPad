import AVFoundation
import SwiftUI

private struct PlaybackPicture: UIViewRepresentable {
    let player: AVPlayer

    final class Surface: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var videoLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        view.videoLayer.videoGravity = .resizeAspect
        view.backgroundColor = .black
        return view
    }
    func updateUIView(_ view: Surface, context: Context) { view.videoLayer.player = player }
    static func dismantleUIView(_ view: Surface, coordinator: ()) { view.videoLayer.player = nil }
}

@MainActor
struct RecordingPlaybackView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var audio = PreviewAudioSession()
    @State private var player: AVPlayer
    @State private var duration: Double = 0
    @State private var position: Double = 0
    @State private var observer: Any?
    @State private var scrubbing = false
    @State private var playing = false
    @State private var errorMessage: String?
    let url: URL

    init(url: URL) {
        self.url = url
        _player = State(initialValue: AVPlayer(url: url))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if ["m4a", "caf"].contains(url.pathExtension.lowercased()) {
                    Image(systemName: "waveform").font(.system(size: 76, weight: .light))
                        .foregroundStyle(CapturePalette.accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityLabel("音频回放")
                } else {
                    PlaybackPicture(player: player)
                        .accessibilityLabel("回放画面")
                }
                HStack(spacing: 14) {
                    Button {
                        if playing { audio.end() } else { play() }
                    } label: {
                        Image(systemName: playing ? "pause.fill" : "play.fill")
                            .frame(width: 44, height: 44)
                    }
                    .disabled(audio.captureInUse)
                    .accessibilityLabel(playing ? "暂停" : "播放")
                    .accessibilityIdentifier("playback.transport")
                    Text(formattedDuration(position))
                    Slider(value: $position, in: 0...max(duration, 0.01), onEditingChanged: { editing in
                        scrubbing = editing
                        if !editing {
                            player.seek(to: CMTime(seconds: position, preferredTimescale: 600),
                                        toleranceBefore: .zero, toleranceAfter: .zero)
                        }
                    }).disabled(duration <= 0).accessibilityLabel("回放进度")
                    Text(formattedDuration(duration))
                }
                .font(.body.monospacedDigit())
                .padding(.horizontal, 18).padding(.vertical, 6)
                .background(CapturePalette.panel)
            }
            .background(CapturePalette.canvas)
            .navigationTitle("录制回放")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    ErrorReportButton {
                        AudioDiagnostics.shared.reportSnapshot(page: .playback)
                            + "\n位置 \(formattedDuration(position)) / \(formattedDuration(duration)) · \(playing ? "播放中" : "已暂停")"
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { audio.end(); dismiss() }.accessibilityIdentifier("playback.close")
                }
            }
        }
        .onAppear {
            if observer == nil {
                observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 5), queue: .main) { time in
                    if !scrubbing, time.seconds.isFinite { position = min(max(0, time.seconds), duration) }
                }
            }
            play()
        }
        .task {
            guard let length = try? await player.currentItem?.asset.load(.duration),
                  !Task.isCancelled, length.seconds.isFinite, length.seconds > 0 else { return }
            duration = length.seconds
        }
        .onReceive(player.publisher(for: \.timeControlStatus, options: [.initial, .new]).receive(on: DispatchQueue.main)) { _ in
            playing = player.timeControlStatus != .paused
            audio.endIfPaused()
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { audio.end() } }
        .onDisappear {
            if let observer { player.removeTimeObserver(observer); self.observer = nil }
            audio.end()
        }
        .alert("无法回放", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("关闭") { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
    }

    private func play() {
        guard scenePhase == .active else { return }
        do {
            try audio.begin(player: player)
            if let end = player.currentItem?.duration, end.isNumeric, player.currentTime() >= end {
                player.seek(to: .zero)
            }
            try audio.play()
        } catch {
            AudioDiagnostics.shared.record("playback.failed", error: error)
            errorMessage = error.localizedDescription
        }
    }
}
