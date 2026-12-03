import AVFoundation
import Combine
import UIKit

protocol ManagedAudioSession: AnyObject {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
    func setPreferredInput(_ input: AVAudioSessionPortDescription?) throws
    func setPreferredIOBufferDuration(_ duration: TimeInterval) throws
}

extension AVAudioSession: ManagedAudioSession {}

/// The only writer of the shared session. Capture has priority over every preview lease.
final class AudioSessionOwner {
    static let shared = AudioSessionOwner(session: AVAudioSession.sharedInstance())
    static let ownershipChanged = Notification.Name("RiffCapture.audioSessionOwnershipChanged")

    struct PreviewToken: Hashable {
        fileprivate let id = UUID()
    }

    enum OwnershipError: LocalizedError {
        case captureInUse
        case previewExpired
        case captureNotActive

        var errorDescription: String? {
            switch self {
            case .captureInUse: return "录制正在使用音频设备，请先停止录制再回放。"
            case .previewExpired: return "回放已暂停，请重新打开回放或编辑页面。"
            case .captureNotActive: return "录制音频会话尚未激活。"
            }
        }
    }

    private struct Preview {
        let token: PreviewToken
        let play: () -> Void
        let pause: () -> Void
    }

    private enum Ownership {
        case none
        case capture(UUID)
        case preview(Preview)
    }

    private let queue = DispatchQueue(label: "RiffCapture.audio-session-owner")
    private let session: ManagedAudioSession
    private let record: (String, Error?) -> Void
    private var ownership: Ownership = .none

    init(session: ManagedAudioSession,
         record: @escaping (String, Error?) -> Void = { AudioDiagnostics.shared.record($0, error: $1) }) {
        self.session = session
        self.record = record
    }

    @discardableResult
    func activateCapture(source: CaptureAudioSource = .builtInMicrophone) throws -> UUID {
        try queue.sync {
            revokePreview()
            ownership = .none
            do {
                try call("audio.capture.setCategory") {
                    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                }
                // Negotiate before activation so toggling monitoring during a take never restarts hardware I/O.
                let bufferDuration = source == .usb ? 0.0025 : 0.005
                do {
                    try call("audio.capture.setPreferredIOBufferDuration") { try session.setPreferredIOBufferDuration(bufferDuration) }
                } catch { /* The failed preference is recorded by call(_:_:). */ }
                try call("audio.capture.setActive(true)") { try session.setActive(true, options: []) }
                let token = UUID()
                ownership = .capture(token)
                notifyChange()
                return token
            } catch {
                deactivateAfterFailedActivation()
                throw error
            }
        }
    }

    func preferInput(_ input: AVAudioSessionPortDescription, token: UUID) throws {
        try queue.sync {
            guard case .capture(let current) = ownership, current == token else { throw OwnershipError.captureNotActive }
            try call("audio.capture.setPreferredInput.\(input.portType.rawValue)") {
                try session.setPreferredInput(input)
            }
        }
    }

    func releaseCapture(token: UUID) throws {
        try queue.sync {
            guard case .capture(let current) = ownership, current == token else { return }
            ownership = .none
            defer { notifyChange() }
            try call("audio.capture.setActive(false,notifyOthers)") {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    func acquirePreview(player: AVPlayer) throws -> PreviewToken {
        try acquirePreview(play: { [weak player] in player?.play() }, pause: { [weak player] in player?.pause() })
    }

    // Closures also make ownership and failure races testable without opening the device audio route.
    func acquirePreview(play: @escaping () -> Void, pause: @escaping () -> Void) throws -> PreviewToken {
        try queue.sync {
            if case .capture = ownership {
                record("audio.preview.blockedByCapture", nil)
                throw OwnershipError.captureInUse
            }
            revokePreview()
            ownership = .none
            do {
                try call("audio.preview.setCategory") { try session.setCategory(.playback, mode: .default, options: []) }
                try call("audio.preview.setActive(true)") { try session.setActive(true, options: []) }
                let token = PreviewToken()
                ownership = .preview(Preview(token: token, play: play, pause: pause))
                notifyChange()
                return token
            } catch {
                deactivateAfterFailedActivation()
                throw error
            }
        }
    }

    func isCurrent(_ token: PreviewToken) -> Bool {
        queue.sync {
            if case .preview(let current) = ownership { return current.token == token }
            return false
        }
    }

    var isCaptureActive: Bool {
        queue.sync { if case .capture = ownership { return true }; return false }
    }

    func validatePreview(_ token: PreviewToken) throws {
        try queue.sync { _ = try preview(for: token) }
    }

    func playPreview(_ token: PreviewToken) throws {
        try queue.sync { try preview(for: token).play() }
    }

    func releasePreview(_ token: PreviewToken) throws {
        try queue.sync {
            guard case .preview(let current) = ownership, current.token == token else { return }
            ownership = .none
            current.pause()
            defer { notifyChange() }
            try call("audio.preview.setActive(false,notifyOthers)") {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    private func preview(for token: PreviewToken) throws -> Preview {
        if case .capture = ownership { throw OwnershipError.captureInUse }
        guard case .preview(let current) = ownership, current.token == token else { throw OwnershipError.previewExpired }
        return current
    }

    private func revokePreview() {
        if case .preview(let current) = ownership {
            current.pause()
            record("audio.preview.revoked", nil)
        }
    }

    private func deactivateAfterFailedActivation() {
        ownership = .none
        do {
            try call("audio.activationFailure.setActive(false,notifyOthers)") {
                try session.setActive(false, options: .notifyOthersOnDeactivation)
            }
        } catch { /* Preserve the original activation error; both failures have been recorded. */ }
        notifyChange()
    }

    private func call(_ event: String, _ operation: () throws -> Void) throws {
        do {
            try operation()
            record(event + ".ok", nil)
        } catch {
            record(event + ".failed", error)
            throw error
        }
    }

    private func notifyChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            NotificationCenter.default.post(name: Self.ownershipChanged, object: self)
        }
    }
}

/// A visible playback page owns one lease; late tasks may validate it, but may never mint another.
@MainActor
final class PreviewAudioSession: ObservableObject {
    @Published private(set) var isActive = false
    @Published private(set) var captureInUse = false
    private let owner: AudioSessionOwner
    private var token: AudioSessionOwner.PreviewToken?
    private weak var player: AVPlayer?
    private var observations: [NSObjectProtocol] = []

    init(owner: AudioSessionOwner = .shared) {
        self.owner = owner
        captureInUse = owner.isCaptureActive
        let center = NotificationCenter.default
        observations.append(center.addObserver(forName: AudioSessionOwner.ownershipChanged, object: owner, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshOwnership() }
        })
        observations.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.end() }
        })
        observations.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            guard let value = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: value) == .began else { return }
            MainActor.assumeIsolated { self?.end() }
        })
    }

    deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
        // The owner rejects an expired token before touching the shared session.
        if let token { try? owner.releasePreview(token) }
    }

    func begin(player: AVPlayer) throws {
        if let token, self.player === player, owner.isCurrent(token) {
            isActive = true
            return
        }
        end()
        self.player = player
        do {
            token = try owner.acquirePreview(player: player)
            captureInUse = false
            isActive = true
        } catch {
            refreshOwnership()
            throw error
        }
    }

    func validate() throws {
        guard let token else { throw AudioSessionOwner.OwnershipError.previewExpired }
        try owner.validatePreview(token)
    }

    func leaseToken() throws -> AudioSessionOwner.PreviewToken {
        guard let token else { throw AudioSessionOwner.OwnershipError.previewExpired }
        try owner.validatePreview(token)
        return token
    }

    func validate(_ expected: AudioSessionOwner.PreviewToken) throws {
        guard token == expected else { throw AudioSessionOwner.OwnershipError.previewExpired }
        try owner.validatePreview(expected)
    }

    func play() throws {
        guard let token else { throw AudioSessionOwner.OwnershipError.previewExpired }
        try owner.playPreview(token)
    }

    func endIfPaused() {
        // A queued player notification may arrive after playback has resumed.
        guard token != nil, player?.timeControlStatus == .paused else { return }
        end()
    }

    func end() {
        let previous = token
        token = nil
        isActive = false
        if let previous { try? owner.releasePreview(previous) }
        captureInUse = owner.isCaptureActive
    }

    private func refreshOwnership() {
        captureInUse = owner.isCaptureActive
        guard let token, owner.isCurrent(token) else {
            self.token = nil
            isActive = false
            return
        }
        isActive = true
    }
}
