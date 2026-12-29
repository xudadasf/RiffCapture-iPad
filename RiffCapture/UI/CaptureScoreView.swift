import SwiftUI
import WebKit

struct CaptureScore: Identifiable, Codable {
    private enum CodingKeys: String, CodingKey { case filename, data }
    let id = UUID()
    let filename: String
    let data: Data

    static func read(from url: URL) async throws -> Self {
        guard url.pathExtension.lowercased() == "gp" else {
            throw CaptureError.message("请选择扩展名为 .gp 的 Guitar Pro 文件。")
        }
        return try await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try Self(filename: url.lastPathComponent, data: Data(contentsOf: url))
        }.value
    }
}

struct LastCaptureScore {
    var file = URL.applicationSupportDirectory.appendingPathComponent("LastCaptureScore.plist")

    func load() throws -> CaptureScore? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try PropertyListDecoder().decode(CaptureScore.self, from: Data(contentsOf: file))
    }

    func save(_ score: CaptureScore) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(score).write(to: file, options: .atomic)
    }

    func clear() throws {
        if FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
    }
}

enum CaptureScoreState: Equatable {
    case loading
    case ready
    case failed(String)
}

struct PreparedCaptureScore {
    let scoreAudioURL: URL
    let clickURL: URL
    let bpm: Double
    let beatsPerBar: Int
    let beatUnit: Int
    let countInBoundaries: [Double]
    let duration: Double
    let barsPerLine: Int
    var overlayDirectory: URL { overlayStorage.directory }
    fileprivate let storage: PreparedScoreStorage
    fileprivate let overlayStorage: PreparedScoreStorage
}

struct PreparedEditScore: Identifiable {
    let id: UUID
    let filename: String
    fileprivate let storage: PreparedScoreStorage
    var directory: URL { storage.directory }
}

fileprivate enum ScorePreparationResult {
    case recording(PreparedCaptureScore)
    case editing(PreparedScoreStorage)
}

fileprivate final class PreparedScoreStorage {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PreparedScore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

struct CaptureScoreView: UIViewRepresentable {
    let score: CaptureScore
    let barsPerLine: Int
    let playbackSeconds: Double
    let isPlaying: Bool
    @Binding var state: CaptureScoreState
    @Binding var prepared: PreparedCaptureScore?
    var onEditScore: ((PreparedEditScore) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.userContentController.addScriptMessageHandler(context.coordinator, contentWorld: .page, name: "captureScore")
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = context.coordinator
        view.scrollView.contentInsetAdjustmentBehavior = .never
        view.scrollView.isScrollEnabled = false
        guard let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "ScoreWeb") else {
            DispatchQueue.main.async { state = .failed("随 App 安装的谱面资源缺失。") }
            return view
        }
        view.loadFileURL(index, allowingReadAccessTo: index.deletingLastPathComponent())
        return view
    }

    func updateUIView(_ view: WKWebView, context: Context) {
        let coordinator = context.coordinator
        let previous = coordinator.parent
        coordinator.parent = self
        guard coordinator.pageLoaded else { return }
        if previous.score.id != score.id {
            coordinator.prepare(in: view)
            return
        }
        if previous.barsPerLine != barsPerLine {
            coordinator.run("setBarsPerLine", arguments: [barsPerLine], in: view)
        }
        if prepared != nil, playbackSeconds.isFinite,
           previous.playbackSeconds != playbackSeconds || previous.isPlaying != isPlaying {
            coordinator.run("followCaptureTime", arguments: [playbackSeconds, isPlaying], in: view)
        }
    }

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        coordinator.isAttached = false
        coordinator.cancelPreparation()
        view.evaluateJavaScript("window.cancelCaptureScore?.(); null;")
        view.navigationDelegate = nil
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "captureScore", contentWorld: .page)
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandlerWithReply {
        var parent: CaptureScoreView
        var pageLoaded = false
        var isAttached = true
        private var job: ScoreAudioPreparation?
        private let writerQueue = DispatchQueue(label: "com.riffcapture.score-audio-writer")

        init(parent: CaptureScoreView) { self.parent = parent }

        func webView(_ view: WKWebView, didFinish navigation: WKNavigation!) {
            pageLoaded = true
            prepare(in: view)
        }

        func prepare(in view: WKWebView) {
            cancelPreparation()
            do {
                let current = try ScoreAudioPreparation(overlayOnly: parent.onEditScore != nil)
                job = current
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isAttached, self.job === current else { return }
                    self.parent.prepared = nil
                    self.parent.state = .loading
                }
                var soundFont: Any = NSNull()
                if parent.onEditScore == nil {
                    guard let url = Bundle.main.url(forResource: "sonivox", withExtension: "sf3", subdirectory: "ScoreWeb/soundfont") else {
                        throw ScorePreparationError.message("随 App 安装的谱音资源缺失。")
                    }
                    soundFont = try Data(contentsOf: url).base64EncodedString()
                }
                run("loadCaptureScore", arguments: [parent.score.data.base64EncodedString(), soundFont, parent.barsPerLine, current.token], in: view)
            } catch { fail(error) }
        }

        func cancelPreparation() {
            let previous = job
            job = nil
            writerQueue.async { previous?.cancel() }
        }

        private func fail(_ error: Error) {
            guard isAttached else { return }
            cancelPreparation()
            parent.prepared = nil
            parent.state = .failed(error.localizedDescription)
        }

        func webView(_ view: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
        func webView(_ view: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }
        func webViewWebContentProcessDidTerminate(_ view: WKWebView) {
            fail(ScorePreparationError.message("谱面已关闭，请重新选择谱子。"))
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage, replyHandler: @escaping (Any?, String?) -> Void) {
            guard isAttached, message.frameInfo.isMainFrame, let body = message.body as? [String: Any],
                  let current = job, body["token"] as? String == current.token else {
                replyHandler(nil, "谱面准备已取消")
                return
            }
            let overlayEvent = (body["event"] as? String)?.hasPrefix("overlay") == true
            if body["event"] as? String == "overlayBegin", body["density"] as? Int == parent.barsPerLine {
                parent.state = .loading
            }
            writerQueue.async { [weak self] in
                let result = Result { try current.receive(body) }
                DispatchQueue.main.async {
                    guard let self, self.isAttached, self.job === current else {
                        replyHandler(nil, "谱面准备已取消")
                        return
                    }
                    switch result {
                    case .success(let prepared):
                        if case .recording(let score)? = prepared, score.barsPerLine == self.parent.barsPerLine {
                            self.parent.prepared = score
                            self.parent.state = .ready
                        } else if case .editing(let storage)? = prepared {
                            self.parent.state = .ready
                            let score = self.parent.score
                            self.parent.onEditScore?(PreparedEditScore(id: score.id, filename: score.filename, storage: storage))
                        }
                        replyHandler(true, nil)
                    case .failure(let error):
                        if !overlayEvent { self.fail(error) }
                        replyHandler(nil, error.localizedDescription)
                    }
                }
            }
        }

        func run(_ function: String, arguments: [Any] = [], in view: WKWebView) {
            guard let json = try? JSONSerialization.data(withJSONObject: arguments) else {
                fail(ScorePreparationError.message("无法读取谱面数据。"))
                return
            }
            let parameters = String(decoding: json, as: UTF8.self)
            let token = job?.token
            view.evaluateJavaScript("window.\(function)(...\(parameters)); null;") { [weak self] _, error in
                guard let self, self.isAttached, self.job?.token == token else { return }
                if let error { self.fail(error) }
            }
        }
    }
}

fileprivate enum ScorePreparationError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let message): return message }
    }
}

// Every operation runs on the coordinator's serial queue. A reply is sent only after writing a chunk.
fileprivate final class ScoreAudioPreparation {
    let token = UUID().uuidString
    private let overlayOnly: Bool
    private var storage: PreparedScoreStorage?
    private var handles: [String: FileHandle] = [:]
    private var lengths: [String: UInt32] = [:]
    private var completed: Set<String> = []
    private var overlayRevision: Int?
    private var overlayStorage: PreparedScoreStorage?
    private var tileCount = 0
    private var overlayComplete = false

    init(overlayOnly: Bool) throws {
        self.overlayOnly = overlayOnly
        storage = try PreparedScoreStorage()
    }

    func cancel() {
        for handle in handles.values { try? handle.close() }
        handles.removeAll()
        storage = nil
        overlayStorage = nil
    }

    func receive(_ body: [String: Any]) throws -> ScorePreparationResult? {
        guard let storage, let event = body["event"] as? String else {
            throw ScorePreparationError.message("谱面准备已取消。")
        }
        if event == "error" {
            throw ScorePreparationError.message(body["message"] as? String ?? "谱音准备失败。")
        }
        if event.hasPrefix("overlay") {
            try receiveOverlay(event, body)
            return nil
        }
        if event == "ready" {
            guard let revision = body["revision"] as? Int, revision == overlayRevision else { return nil }
            guard overlayComplete, let overlayStorage, body["overlayIssue"] == nil || body["overlayIssue"] is NSNull else {
                let issue = body["overlayIssue"] as? String ?? "谱面图块不完整"
                throw ScorePreparationError.message("未能保存跟谱素材：\(issue)。请重选 GP，或移除谱子后录制。")
            }
            if overlayOnly {
                return .editing(overlayStorage)
            }
            guard completed == Set(["score", "click"]), lengths["score"] == lengths["click"],
                  let duration = body["duration"] as? Double, duration.isFinite, duration > 0,
                  let bpm = body["bpm"] as? Double, bpm.isFinite, bpm > 0,
                  let beats = body["beatsPerBar"] as? Int, beats > 0,
                  let unit = body["beatUnit"] as? Int, unit > 0,
                  let boundaries = body["countInBoundaries"] as? [Double], boundaries.count == beats + 1,
                  let density = body["density"] as? Int, (1...8).contains(density) else {
                throw ScorePreparationError.message("谱音文件尚未完整生成。")
            }
            return .recording(PreparedCaptureScore(scoreAudioURL: storage.directory.appendingPathComponent("score.wav"),
                clickURL: storage.directory.appendingPathComponent("click.wav"), bpm: bpm, beatsPerBar: beats,
                beatUnit: unit, countInBoundaries: boundaries, duration: duration, barsPerLine: density,
                storage: storage, overlayStorage: overlayStorage))
        }
        guard !overlayOnly, let kind = body["kind"] as? String, kind == "score" || kind == "click" else {
            throw ScorePreparationError.message("无法识别谱音数据。")
        }
        switch event {
        case "begin":
            guard lengths[kind] == nil else { throw ScorePreparationError.message("谱音文件重复创建。") }
            let url = storage.directory.appendingPathComponent("\(kind).wav")
            try Self.waveHeader(bytes: 0).write(to: url)
            let handle = try FileHandle(forWritingTo: url)
            handles[kind] = handle
            try handle.seekToEnd()
            lengths[kind] = 0
        case "chunk":
            guard let handle = handles[kind], let length = lengths[kind],
                  let base64 = body["samples"] as? String, base64.utf8.count <= 256_000,
                  let data = Data(base64Encoded: base64), !data.isEmpty, data.count <= 192_000, data.count % 8 == 0,
                  UInt64(length) + UInt64(data.count) <= UInt64(UInt32.max) - 36 else {
                throw ScorePreparationError.message("谱音数据片段无效或文件过大。")
            }
            try handle.write(contentsOf: data)
            lengths[kind] = length + UInt32(data.count)
        case "end":
            guard let handle = handles.removeValue(forKey: kind), let length = lengths[kind], length > 0 else {
                throw ScorePreparationError.message("谱音文件为空。")
            }
            defer { try? handle.close() }
            try handle.seek(toOffset: 0)
            try handle.write(contentsOf: Self.waveHeader(bytes: length))
            try handle.synchronize()
            completed.insert(kind)
        default:
            throw ScorePreparationError.message("无法识别谱音事件。")
        }
        return nil
    }

    private func receiveOverlay(_ event: String, _ body: [String: Any]) throws {
        guard let revision = body["revision"] as? Int else { throw ScorePreparationError.message("缺少谱面布局。") }
        if event == "overlayBegin" {
            overlayRevision = revision
            overlayComplete = false
            tileCount = 0
            overlayStorage = nil
            overlayStorage = try PreparedScoreStorage()
            return
        }
        guard revision == overlayRevision, let directory = overlayStorage?.directory, !overlayComplete else {
            throw ScorePreparationError.message("谱面布局已更新。")
        }
        switch event {
        case "overlayTile":
            guard let index = body["index"] as? Int, index == tileCount, let text = body["png"] as? String,
                  let data = Data(base64Encoded: text), data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
                throw ScorePreparationError.message("谱面图块无效。")
            }
            try data.write(to: directory.appendingPathComponent("tile-\(index).png"))
            tileCount += 1
        case "overlayEnd":
            guard let manifest = body["manifest"] as? [String: Any], let tiles = manifest["tiles"] as? [[String: Any]],
                  !tiles.isEmpty, tiles.count == tileCount else { throw ScorePreparationError.message("谱面图块不完整。") }
            try JSONSerialization.data(withJSONObject: manifest).write(to: directory.appendingPathComponent("manifest.json"))
            _ = try RecordingScoreOverlay(directory: directory)
            overlayComplete = true
        default:
            throw ScorePreparationError.message("谱面图块事件无效。")
        }
    }

    private static func waveHeader(bytes: UInt32) -> Data {
        var data = Data()
        func text(_ value: String) { data.append(contentsOf: value.utf8) }
        func number<T: FixedWidthInteger>(_ value: T) {
            var littleEndian = value.littleEndian
            withUnsafeBytes(of: &littleEndian) { data.append(contentsOf: $0) }
        }
        text("RIFF"); number(bytes + 36); text("WAVEfmt "); number(UInt32(16))
        number(UInt16(3)); number(UInt16(2)); number(UInt32(48_000)); number(UInt32(384_000))
        number(UInt16(8)); number(UInt16(32)); text("data"); number(bytes)
        return data
    }
}
