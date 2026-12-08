import SwiftUI
import UIKit

struct ErrorReportButton: View {
    let snapshot: () -> String
    @State private var draft: Draft?

    private struct Draft: Identifiable {
        let id = UUID()
        let snapshot: String
    }

    var body: some View {
        Button {
            draft = Draft(snapshot: snapshot())
        } label: {
            Label("报告错误", systemImage: "ladybug")
                .font(.subheadline)
                .frame(minHeight: 44)
        }
        .accessibilityIdentifier("report.open")
        .sheet(item: $draft) { item in
            ErrorReportView(id: item.id, snapshot: item.snapshot)
        }
    }
}

private struct ErrorReportView: View {
    @Environment(\.dismiss) private var dismiss
    let id: UUID
    let snapshot: String
    @State private var symptom = ""
    @State private var savedURL: URL?
    @State private var saveError: String?
    @State private var copied = false

    private var report: String {
        AudioDiagnostics.shareableReport(snapshot: snapshot, symptom: symptom)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let savedURL {
                    Section {
                        Label("报告已保存", systemImage: "checkmark.circle")
                            .accessibilityIdentifier("report.saved")
                        ShareLink(item: savedURL) { Label("分享报告", systemImage: "square.and.arrow.up") }
                        Button(copied ? "已复制" : "复制报告") {
                            UIPasteboard.general.string = report
                            copied = true
                        }
                        .accessibilityIdentifier("report.copy")
                    } footer: {
                        Text("文件 → 我的 iPad → RiffCapture → 错误报告")
                    }
                } else {
                    Section("发生了什么？") {
                        TextField("现象或复现步骤（选填）", text: $symptom, axis: .vertical)
                            .lineLimit(2...5)
                            .onChange(of: symptom) { _, value in
                                if value.count > 1000 { symptom = String(value.prefix(1000)) }
                            }
                            .accessibilityIdentifier("report.symptom")
                    }
                }
                Section("现场信息") {
                    Text(snapshot)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .accessibilityIdentifier("report.snapshot")
                }
            }
            .navigationTitle("报告错误")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(savedURL == nil ? "取消" : "完成") { dismiss() }
                        .accessibilityIdentifier("report.close")
                }
                if savedURL == nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存报告", action: save)
                            .accessibilityIdentifier("report.save")
                    }
                }
            }
            .alert("未能保存报告", isPresented: Binding(get: { saveError != nil },
                set: { if !$0 { saveError = nil } })) {
                Button("关闭") { saveError = nil }
            } message: { Text(saveError ?? "") }
        }
    }

    private func save() {
        do {
            let directory = URL.documentsDirectory.appending(component: "错误报告", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let timestamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
            let url = directory.appending(component: "RiffCapture-\(timestamp)-\(id.uuidString.prefix(8)).txt")
            try report.write(to: url, atomically: true, encoding: .utf8)
            savedURL = url
        } catch { saveError = error.localizedDescription }
    }
}
