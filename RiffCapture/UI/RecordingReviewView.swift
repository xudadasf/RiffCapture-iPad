import SwiftUI

struct RecordingReviewView: View {
    @ObservedObject var library: RecordingLibrary
    let review: RecordingMetadata
    @State private var playing = false
    @State private var confirmingDiscard = false
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Image(systemName: review.mode == .audioOnly ? "waveform" : "video")
                    .font(.title).foregroundStyle(CapturePalette.accent)
                Text("录制已结束").font(.title2.bold())
                Text("\(formattedDuration(review.duration)) · \(review.inputName)").monospacedDigit()
                    .foregroundStyle(.secondary)
                if let warning = review.warning { Text(warning).font(.footnote).foregroundStyle(.orange) }
            }
            HStack(spacing: 16) {
                Button("放弃", role: .destructive) { confirmingDiscard = true }
                    .accessibilityIdentifier("review.discard")
                Button("回放", systemImage: "play.fill") { playing = true }
                    .accessibilityIdentifier("review.play")
                Button("保存") { resolve(save: true) }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("review.save")
            }
            .buttonStyle(.bordered).controlSize(.large)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .presentationDetents([.height(252)])
        .interactiveDismissDisabled()
        .fullScreenCover(isPresented: $playing) { RecordingPlaybackView(url: library.reviewOutput(review)) }
        .alert("放弃这次录制？", isPresented: $confirmingDiscard) {
            Button("继续保留", role: .cancel) {}
            Button("确认放弃", role: .destructive) { resolve(save: false) }
        } message: { Text("这次录制的原始素材将被删除。") }
        .alert("无法处理录制", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("知道了") { failure = nil }
        } message: { Text(failure ?? "") }
    }

    private func resolve(save: Bool) {
        do { try library.resolveReview(id: review.id, save: save) }
        catch { failure = error.localizedDescription }
    }
}
