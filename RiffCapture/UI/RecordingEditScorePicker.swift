import SwiftUI
import UniformTypeIdentifiers

struct RecordingEditScorePicker: View {
    let currentName: String?
    let hasRecordedScore: Bool
    let useScore: (PreparedEditScore) -> Void
    let restoreRecorded: () -> Void
    let report: (String) -> Void
    @State private var choosing = false
    @State private var document: Document?

    private struct Document: Identifiable {
        let id = UUID()
        let url: URL
    }

    var body: some View {
        Group {
            if currentName != nil || hasRecordedScore {
                Menu {
                    Button("从文件替换 GP", systemImage: "folder") { choosing = true }
                    if currentName != nil {
                        Section {
                            Button(hasRecordedScore ? "恢复录制时的谱面" : "移除所选谱面", action: restoreRecorded)
                        } footer: {
                            Text("谱首对齐原视频 0 秒，剪辑后随画面片段移动。")
                        }
                    }
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("谱面来源").font(.caption).foregroundStyle(CapturePalette.secondaryText)
                            Text(currentName ?? "录制时的谱面").font(.subheadline).lineLimit(2)
                                .foregroundStyle(.primary)
                        }
                        Spacer()
                        Image(systemName: "ellipsis").accessibilityHidden(true)
                    }
                    .padding(.horizontal, 10)
                    .frame(minHeight: 44)
                    .background(CapturePalette.raised, in: RoundedRectangle(cornerRadius: 8))
                }
                .accessibilityLabel("谱面来源")
                .accessibilityValue(currentName ?? "录制时的谱面")
            } else {
                Button("从文件添加 GP", systemImage: "folder.badge.plus") { choosing = true }
                    .buttonStyle(.borderedProminent)
                    .foregroundStyle(CapturePalette.canvas)
                    .accessibilityIdentifier("editScore.import")
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
            do { document = try Document(url: result.get()) }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSUserCancelledError { }
            catch { report(error.localizedDescription) }
        }
        .sheet(item: $document) { file in
            EditScorePreparationView(url: file.url) { prepared in
                guard document?.id == file.id else { return }
                useScore(prepared)
                document = nil
            }
        }
    }
}

private struct EditScorePreparationView: View {
    let url: URL
    let finish: (PreparedEditScore) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var score: CaptureScore?
    @State private var state = CaptureScoreState.loading
    @State private var finished = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(url.lastPathComponent).font(.headline)
                if let score {
                    CaptureScoreView(score: score, barsPerLine: 4, playbackSeconds: 0, isPlaying: false,
                                     state: $state, prepared: .constant(nil), onEditScore: { prepared in
                        guard !finished else { return }
                        finished = true
                        finish(prepared)
                    })
                        .frame(height: 224)
                }
                if case .failed(let message) = state {
                    Text(message).foregroundStyle(.red)
                } else {
                    ProgressView("正在生成滚动谱面…")
                }
            }
            .padding()
            .navigationTitle("导入 GP 谱面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { finished = true; dismiss() } } }
        }
        .onDisappear { finished = true }
        .task {
            do {
                let candidate = try await CaptureScore.read(from: url)
                try Task.checkCancellation()
                score = candidate
            } catch is CancellationError { }
            catch { state = .failed(error.localizedDescription) }
        }
    }
}
