import Foundation
import Combine

struct RecordingMetadata: Codable, Equatable, Identifiable {
    let id: UUID
    let createdAt: Date
    let duration: Double
    let inputName: String
    let isUSBInput: Bool
    let audioOffsetSeconds: Double
    let warning: String?
    var playback: RecordedPlayback? = nil
    var recordingMode: RecordingMode? = nil
    var mode: RecordingMode { recordingMode ?? .video }
}

struct RecordingEntry: Identifiable {
    enum Status {
        case complete
        case reviewNeeded
        case unfinished
    }

    let id: UUID
    let directory: URL
    let createdAt: Date
    let metadata: RecordingMetadata?
    let inputName: String
    let isUSBInput: Bool
    let status: Status
    let outputURL: URL?
    let trimmedURL: URL?
    let editedURL: URL?
    let audioURL: URL?
    let videoURL: URL?
    let warning: String?

    static let trimmedFilename = "trimmed.mp4"
    var trimDestination: URL { directory.appendingPathComponent(Self.trimmedFilename) }

    var mode: RecordingMode { metadata?.mode ?? (outputURL?.pathExtension == "m4a" ? .audioOnly : .video) }

    var hasRemixSources: Bool {
        guard metadata != nil, audioURL != nil, mode == .audioOnly || videoURL != nil else { return false }
        guard let playback = metadata?.playback, playback.backingFilename != nil else { return true }
        guard let url = try? playback.backingURL(in: directory),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }
}

final class RecordingLibrary: ObservableObject {
    @Published private(set) var recordings: [RecordingEntry] = []
    @Published private(set) var pendingReview: RecordingMetadata?
    @Published var errorMessage: String?

    let rootURL: URL
    private var activeDirectory: URL?
    private let files = FileManager.default

    private struct PendingRecording: Codable {
        let id: UUID
        let createdAt: Date
        let inputName: String
        let isUSBInput: Bool
        var failureReason: String?
    }

    init(rootURL: URL? = nil) {
        self.rootURL = rootURL ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Recordings", isDirectory: true)
        do {
            try files.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
            refresh()
        } catch {
            errorMessage = "无法打开录制文件夹：\(error.localizedDescription)"
        }
    }

    func createRecordingDirectory(inputName: String, isUSBInput: Bool) throws -> URL {
        let id = UUID()
        let directory = rootURL.appendingPathComponent(id.uuidString, isDirectory: true)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let pending = PendingRecording(id: id, createdAt: Date(), inputName: inputName,
                                       isUSBInput: isUSBInput, failureReason: nil)
        try encoder.encode(pending).write(to: directory.appendingPathComponent("pending.json"), options: .atomic)
        activeDirectory = directory
        return directory
    }

    func finishRecording(_ result: Result<CapturedTake, Error>) {
        switch result {
        case .success(let take):
            do {
                let review = try metadata(for: take)
                try encoder.encode(review).write(to: take.directory.appendingPathComponent("review.json"), options: .atomic)
            } catch {
                markFailure(error)
                errorMessage = "录制素材已保留，但记录保存失败：\(error.localizedDescription)"
            }
        case .failure(let error):
            if let captureError = error as? CaptureError, case .cancelled = captureError {
                removeEmptyPendingDirectory()
            } else {
                markFailure(error)
                errorMessage = "录制未完成，已保留现有素材：\(error.localizedDescription)"
            }
        }
        activeDirectory = nil
        refresh()
    }

    private func metadata(for take: CapturedTake) throws -> RecordingMetadata {
        guard take.directory.deletingLastPathComponent().standardizedFileURL == rootURL.standardizedFileURL,
              let id = UUID(uuidString: take.directory.lastPathComponent),
              take.duration.isFinite, take.duration > 0, take.audioOffsetSeconds.isFinite,
              nonemptyFile(in: take.directory, name: take.mode.outputFilename) != nil,
              nonemptyFile(in: take.directory, name: "guitar.caf") != nil,
              take.mode == .audioOnly || nonemptyFile(in: take.directory, name: "video.mov") != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let pendingURL = take.directory.appendingPathComponent("pending.json")
        let pending = decode(PendingRecording.self, at: pendingURL)
        return RecordingMetadata(id: id, createdAt: pending?.createdAt ?? Date(),
                                         duration: take.duration, inputName: take.inputName,
                                         isUSBInput: take.isUSBInput, audioOffsetSeconds: take.audioOffsetSeconds,
                                         warning: take.warning, playback: take.playback, recordingMode: take.mode)
    }

    func reviewOutput(_ review: RecordingMetadata) -> URL {
        rootURL.appendingPathComponent(review.id.uuidString).appendingPathComponent(review.mode.outputFilename)
    }

    func resolveReview(id: UUID, save: Bool) throws {
        let folder = rootURL.appendingPathComponent(id.uuidString, isDirectory: true)
        let marker = folder.appendingPathComponent("review.json")
        let committed = folder.appendingPathComponent("take.json")
        guard pendingReview?.id == id, decode(RecordingMetadata.self, at: marker)?.id == id,
              !files.fileExists(atPath: committed.path) else {
            throw CaptureError.message("这条录制的状态已改变，请重新打开。")
        }
        if save {
            try files.moveItem(at: marker, to: committed)
            try? files.removeItem(at: folder.appendingPathComponent("pending.json"))
        } else {
            try files.removeItem(at: folder)
        }
        refresh()
    }

    func deleteRecording(id: UUID) throws {
        guard let recording = recordings.first(where: { $0.id == id }),
              recording.directory != activeDirectory else {
            throw CaptureError.message("找不到可删除的录制。")
        }
        defer { refresh() }
        try files.removeItem(at: recording.directory)
    }

    func refresh() {
        do {
            let directories = try files.contentsOfDirectory(at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .creationDateKey], options: .skipsHiddenFiles)
            var reviews: [RecordingMetadata] = []
            recordings = directories.compactMap { directory in
                guard let id = UUID(uuidString: directory.lastPathComponent),
                      let values = try? directory.resourceValues(forKeys: [.isDirectoryKey, .creationDateKey]),
                      values.isDirectory == true else { return nil }
                let pending = decode(PendingRecording.self, at: directory.appendingPathComponent("pending.json"))
                let decoded = decode(RecordingMetadata.self, at: directory.appendingPathComponent("take.json"))
                let metadata = decoded.flatMap { item in
                    item.id == id && item.duration.isFinite && item.duration > 0 && item.audioOffsetSeconds.isFinite
                        ? item : nil
                }
                if metadata == nil, let review = decode(RecordingMetadata.self, at: directory.appendingPathComponent("review.json")),
                   review.id == id, nonemptyFile(in: directory, name: review.mode.outputFilename) != nil {
                    reviews.append(review)
                    return nil
                }
                let output = nonemptyFile(in: directory, name: metadata?.mode.outputFilename ?? "recording.mp4")
                    ?? nonemptyFile(in: directory, name: "recording.m4a")
                let status: RecordingEntry.Status = output == nil ? .unfinished : (metadata == nil ? .reviewNeeded : .complete)
                return RecordingEntry(id: id, directory: directory,
                    createdAt: metadata?.createdAt ?? pending?.createdAt ?? values.creationDate ?? .distantPast,
                    metadata: metadata, inputName: metadata?.inputName ?? pending?.inputName ?? "音源记录不可用",
                    isUSBInput: metadata?.isUSBInput ?? pending?.isUSBInput ?? false,
                    status: status, outputURL: output,
                    trimmedURL: nonemptyFile(in: directory, name: RecordingEntry.trimmedFilename),
                    editedURL: nonemptyFile(in: RecordingEdit.outputDirectory(in: directory), name: output?.pathExtension == "m4a" ? "edited.m4a" : "edited.mp4")
                        ?? nonemptyFile(in: directory, name: "edited.mp4"),
                    audioURL: nonemptyFile(in: directory, name: "guitar.caf"),
                    videoURL: nonemptyFile(in: directory, name: "video.mov"),
                    warning: metadata?.warning ?? pending?.failureReason)
            }.sorted { $0.createdAt > $1.createdAt }
            let next = reviews.min { $0.createdAt < $1.createdAt }
            if pendingReview != next { pendingReview = next }
        } catch {
            errorMessage = "无法读取录制列表：\(error.localizedDescription)"
        }
    }

    private func markFailure(_ error: Error) {
        guard let directory = activeDirectory else { return }
        let url = directory.appendingPathComponent("pending.json")
        guard var pending = decode(PendingRecording.self, at: url) else { return }
        pending.failureReason = error.localizedDescription
        try? encoder.encode(pending).write(to: url, options: .atomic)
    }

    private func removeEmptyPendingDirectory() {
        guard let directory = activeDirectory,
              directory.standardizedFileURL.deletingLastPathComponent() == rootURL.standardizedFileURL,
              UUID(uuidString: directory.lastPathComponent) != nil,
              let contents = try? files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil),
              contents.allSatisfy({ $0.lastPathComponent == "pending.json" }) else { return }
        // Cancellation is not evidence that captured or imported materials are disposable.
        try? files.removeItem(at: directory)
    }

    private func nonemptyFile(in directory: URL, name: String) -> URL? {
        let url = directory.appendingPathComponent(name)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { return nil }
        return url
    }

    private func decode<T: Decodable>(_ type: T.Type, at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    private var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }
}
