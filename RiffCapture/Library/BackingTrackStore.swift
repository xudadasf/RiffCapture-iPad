import AVFoundation
import Combine
import Foundation

struct BackingTrackInfo: Codable, Equatable {
    let filename: String
    let displayName: String
    let duration: Double
}

@MainActor
final class BackingTrackStore: ObservableObject {
    @Published private(set) var selected: BackingTrackInfo?
    let directory: URL

    var selectedURL: URL? {
        selected.map { directory.appendingPathComponent($0.filename) }
    }

    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Backing", isDirectory: true)
        let selection = self.directory.appendingPathComponent("selection.json")
        if let data = try? Data(contentsOf: selection),
           let info = try? JSONDecoder().decode(BackingTrackInfo.self, from: data),
           info.filename == URL(fileURLWithPath: info.filename).lastPathComponent,
           UUID(uuidString: URL(fileURLWithPath: info.filename).deletingPathExtension().lastPathComponent) != nil,
           info.duration.isFinite, info.duration > 0,
           FileManager.default.fileExists(atPath: self.directory.appendingPathComponent(info.filename).path) {
            selected = info
        }
    }

    func importTrack(from source: URL) async throws {
        let folder = directory
        let info = try await Task.detached(priority: .userInitiated) {
            let scoped = source.startAccessingSecurityScopedResource()
            defer { if scoped { source.stopAccessingSecurityScopedResource() } }
            let ext = source.pathExtension.lowercased()
            guard ["mp3", "m4a", "wav", "aif", "aiff", "caf", "aac"].contains(ext) else {
                throw CaptureError.message("请选择 MP3、M4A、WAV、AIFF、CAF 或 AAC 音频文件。")
            }
            let files = FileManager.default
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            let filename = UUID().uuidString + "." + ext
            let destination = folder.appendingPathComponent(filename)
            do {
                try files.copyItem(at: source, to: destination)
                let audio = try AVAudioFile(forReading: destination)
                let duration = Double(audio.length) / audio.processingFormat.sampleRate
                guard duration.isFinite, duration > 0, audio.processingFormat.channelCount > 0 else {
                    throw CaptureError.message("伴奏没有可播放的音频内容。")
                }
                return BackingTrackInfo(filename: filename, displayName: source.lastPathComponent, duration: duration)
            } catch {
                try? files.removeItem(at: destination)
                throw error
            }
        }.value
        let previous = selectedURL
        do {
            try JSONEncoder().encode(info).write(to: directory.appendingPathComponent("selection.json"), options: .atomic)
        } catch {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(info.filename))
            throw error
        }
        selected = info
        if let previous { try? FileManager.default.removeItem(at: previous) }
    }

    nonisolated static func snapshot(source: URL, in directory: URL) throws -> URL {
        let ext = source.pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }.prefix(12)
        let destination = directory.appendingPathComponent("backing." + (ext.isEmpty ? "audio" : String(ext)))
        let temporary = directory.appendingPathComponent(".backing-\(UUID().uuidString)")
        let files = FileManager.default
        defer { try? files.removeItem(at: temporary) }
        try files.copyItem(at: source, to: temporary)
        try files.moveItem(at: temporary, to: destination)
        return destination
    }

    func removeSelection() throws {
        let previous = selectedURL
        let selection = directory.appendingPathComponent("selection.json")
        if FileManager.default.fileExists(atPath: selection.path) {
            try FileManager.default.removeItem(at: selection)
        }
        selected = nil
        if let previous { try? FileManager.default.removeItem(at: previous) }
    }
}
