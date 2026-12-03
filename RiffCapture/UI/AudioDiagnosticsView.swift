import SwiftUI
import UIKit

struct AudioDiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var capture: CaptureService
    @Binding var manuallyReleased: Bool
    @Binding var lastIssue: String?
    let canRedetect: Bool
    let canRelease: Bool
    let redetect: () -> Void
    let release: () -> Void
    @State private var sessionReport = "正在读取诊断…"
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("切换 App 前可点「释放音频」，在日志中查看停用结果并复制诊断。返回后点「重新检测」恢复输入。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    Button("重新检测", action: redetect)
                        .disabled(!canRedetect)
                        .accessibilityIdentifier("audioDiagnostics.redetect")
                    Button("释放音频", action: release)
                        .disabled(!canRelease || manuallyReleased)
                        .accessibilityIdentifier("audioDiagnostics.release")
                    Spacer()
                    Button(copied ? "已复制" : "复制诊断") {
                        refresh()
                        UIPasteboard.general.string = status + "\n\n" + sessionReport
                        copied = true
                    }
                    .accessibilityIdentifier("audioDiagnostics.copy")
                }
                .buttonStyle(.bordered)
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(status)
                            .accessibilityIdentifier("audioDiagnostics.status")
                        Text(sessionReport)
                            .accessibilityIdentifier("audioDiagnostics.report")
                    }
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                }
            }
            .padding()
            .navigationTitle("USB 音频诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                        .accessibilityIdentifier("audioDiagnostics.close")
                }
            }
            .task {
                AudioDiagnostics.shared.record("ui diagnostics opened")
                while !Task.isCancelled {
                    refresh()
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                }
            }
        }
    }

    private var status: String {
        var status = "录制服务当前状态\nphase=\(capture.phase.rawValue)\nstatus=\(capture.statusMessage)\ninput=\(capture.inputName) USB=\(capture.isUSBInput)\nmonitor=\(capture.monitorMode.rawValue) \(capture.monitorMessage)\n手动暂停预览=\(manuallyReleased)"
        if let lastIssue { status += "\n最近失败（保留）：\(lastIssue)" }
        status += "\n\n输入采样（最近一次刷新）\n\(capture.inputStatsDescription)"
        return status
    }

    private func refresh() {
        sessionReport = AudioDiagnostics.shared.report()
    }
}
