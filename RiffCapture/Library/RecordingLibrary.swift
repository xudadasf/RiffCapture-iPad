import Foundation
import Combine

struct RecordingMetadata: Codable, Equatable {
    let id: UUID
    let createdAt: Date
    let duration: Double
    let inputName: String
    let isUSBInput: Bool
    let audioOffsetSeconds: Double
    let warning: String?
    var playback: RecordedPlayback? = nil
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

    var hasRemixSources: Bool {
        guard metadata != nil, audioURL != nil, videoURL != nil else { return false }
        guard let playback = metadata?.playback, playback.backingFilename != nil else { return true }
        guard let url = try? playback.backingURL(in: directory),
              let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]) else { return false }
        return values.isRegularFile == true && (values.fileSize ?? 0) > 0
    }
}

final class RecordingLibrary: ObservableObject {
    @Published private(set) var recordings: [RecordingEntry] = []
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
                try save(take)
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

    func save(_ take: CapturedTake) throws {
        guard take.directory.deletingLastPathComponent().standardizedFileURL == rootURL.standardizedFileURL,
              let id = UUID(uuidString: take.directory.lastPathComponent),
              take.duration.isFinite, take.duration > 0, take.audioOffsetSeconds.isFinite,
              nonemptyFile(in: take.directory, name: "recording.mp4") != nil,
              nonemptyFile(in: take.directory, name: "guitar.caf") != nil,
              nonemptyFile(in: take.directory, name: "video.mov") != nil else {
            throw CocoaError(.fileWriteInvalidFileName)
        }
        let pendingURL = take.directory.appendingPathComponent("pending.json")
        let pending = decode(PendingRecording.self, at: pendingURL)
        let metadata = RecordingMetadata(id: id, createdAt: pending?.createdAt ?? Date(),
                                         duration: take.duration, inputName: take.inputName,
                                         isUSBInput: take.isUSBInput, audioOffsetSeconds: take.audioOffsetSeconds,
                                         warning: take.warning, playback: take.playback)
        try encoder.encode(metadata).write(to: take.directory.appendingPathComponent("take.json"), options: .atomic)
        // A stale pending marker is harmless: readable completed metadata wins on reload.
        try? files.removeItem(at: pendingURL)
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
                let output = nonemptyFile(in: directory, name: "recording.mp4")
                let status: RecordingEntry.Status = output == nil ? .unfinished : (metadata == nil ? .reviewNeeded : .complete)
                return RecordingEntry(id: id, directory: directory,
                    createdAt: metadata?.createdAt ?? pending?.createdAt ?? values.creationDate ?? .distantPast,
                    metadata: metadata, inputName: metadata?.inputName ?? pending?.inputName ?? "音源记录不可用",
                    isUSBInput: metadata?.isUSBInput ?? pending?.isUSBInput ?? false,
                    status: status, outputURL: output,
                    trimmedURL: nonemptyFile(in: directory, name: RecordingEntry.trimmedFilename),
                    editedURL: nonemptyFile(in: RecordingEdit.outputDirectory(in: directory), name: "edited.mp4")
                        ?? nonemptyFile(in: directory, name: "edited.mp4"),
                    audioURL: nonemptyFile(in: directory, name: "guitar.caf"),
                    videoURL: nonemptyFile(in: directory, name: "video.mov"),
                    warning: metadata?.warning ?? pending?.failureReason)
            }.sorted { $0.createdAt > $1.createdAt }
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
