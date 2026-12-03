import AVFoundation
import UIKit
import XCTest
@testable import RiffCapture

final class AudioSessionOwnerTests: XCTestCase {
    func testBufferPreferenceIsRequestedBeforeActivationForEachSource() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        for (source, seconds) in [(CaptureAudioSource.usb, 0.0025), (.builtInMicrophone, 0.005)] {
            let previous = session.calls.count
            let token = try owner.activateCapture(source: source)
            XCTAssertEqual(Array(session.calls.dropFirst(previous)),
                           [.category(.playAndRecord, .default, [.defaultToSpeaker]), .buffer(seconds), .active(true, [])])
            try owner.releaseCapture(token: token)
        }
    }

    func testCaptureUsesDefaultModeAndRejectedBufferPreferenceDoesNotBlockActivation() throws {
        let session = SessionDouble()
        session.reject = { if case .buffer = $0 { return true }; return false }
        var failures: [String] = []
        let owner = AudioSessionOwner(session: session) { event, error in if error != nil { failures.append(event) } }
        let token = try owner.activateCapture()
        XCTAssertEqual(session.calls.first, .category(.playAndRecord, .default, [.defaultToSpeaker]))
        XCTAssertEqual(session.calls.last, .active(true, []))
        XCTAssertEqual(failures, ["audio.capture.setPreferredIOBufferDuration.failed"])
        try owner.releaseCapture(token: token)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
    }

    func testCaptureRevokesPreviewAndLateReleaseOrPlayCannotChangeSession() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        var pauses = 0
        var plays = 0
        let old = try owner.acquirePreview(play: { plays += 1 }, pause: { pauses += 1 })
        try owner.playPreview(old)
        let capture = try owner.activateCapture()
        XCTAssertEqual(plays, 1)
        XCTAssertEqual(pauses, 1)
        let calls = session.calls
        try owner.releasePreview(old)
        XCTAssertThrowsError(try owner.validatePreview(old))
        XCTAssertThrowsError(try owner.playPreview(old))
        XCTAssertThrowsError(try owner.acquirePreview(play: {}, pause: {}))
        XCTAssertEqual(session.calls, calls)
        XCTAssertEqual(plays, 1)
        try owner.releaseCapture(token: capture)
    }

    func testOlderPreviewCannotReleaseOrReplayNewPreview() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        var oldPauses = 0
        var newPlays = 0
        let first = try owner.acquirePreview(play: {}, pause: { oldPauses += 1 })
        let second = try owner.acquirePreview(play: { newPlays += 1 }, pause: {})
        let calls = session.calls
        try owner.releasePreview(first)
        XCTAssertThrowsError(try owner.playPreview(first))
        XCTAssertEqual(session.calls, calls)
        XCTAssertEqual(oldPauses, 1)
        try owner.playPreview(second)
        XCTAssertEqual(newPlays, 1)
        try owner.releasePreview(second)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
    }

    func testOldCaptureLeaseDoesNotDeactivateNewCapture() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        let first = try owner.activateCapture()
        let second = try owner.activateCapture()
        let calls = session.calls
        try owner.releaseCapture(token: first)
        XCTAssertEqual(session.calls, calls)
        try owner.releaseCapture(token: second)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
    }

    func testFailedActivationIsRecordedAndDoesNotLeaveAnOwner() throws {
        let session = SessionDouble()
        session.reject = { $0 == .active(true, []) }
        var failures: [String] = []
        let owner = AudioSessionOwner(session: session) { event, error in if error != nil { failures.append(event) } }
        XCTAssertThrowsError(try owner.activateCapture())
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
        XCTAssertEqual(failures, ["audio.capture.setActive(true).failed"])
        session.reject = nil
        let preview = try owner.acquirePreview(play: {}, pause: {})
        XCTAssertTrue(owner.isCurrent(preview))
        try owner.releasePreview(preview)
    }

    func testFailedReleaseStillInvalidatesTokenAndCannotAffectNextCapture() throws {
        let session = SessionDouble()
        var failures: [String] = []
        let owner = AudioSessionOwner(session: session) { event, error in if error != nil { failures.append(event) } }
        let preview = try owner.acquirePreview(play: {}, pause: {})
        session.reject = { $0 == .active(false, .notifyOthersOnDeactivation) }
        XCTAssertThrowsError(try owner.releasePreview(preview))
        XCTAssertFalse(owner.isCurrent(preview))
        session.reject = nil
        let capture = try owner.activateCapture()
        let calls = session.calls
        try owner.releasePreview(preview)
        XCTAssertEqual(session.calls, calls)
        XCTAssertEqual(failures, ["audio.preview.setActive(false,notifyOthers).failed"])
        try owner.releaseCapture(token: capture)
    }

    func testConcurrentSessionRequestsAreSerialized() {
        let session = SessionDouble()
        session.delay = 0.001
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        DispatchQueue.concurrentPerform(iterations: 16) { _ in
            do {
                let token = try owner.activateCapture()
                try owner.releaseCapture(token: token)
            } catch { XCTFail("Unexpected fake session error: \(error)") }
        }
        XCTAssertEqual(session.maximumConcurrentCalls, 1)
    }

    @MainActor
    func testBackgroundReleasesPreviewAndLateDeinitCannotReleaseCapture() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        var preview: PreviewAudioSession? = PreviewAudioSession(owner: owner)
        let player = AVPlayer()
        try preview?.begin(player: player)
        XCTAssertTrue(try XCTUnwrap(preview).isActive)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertFalse(try XCTUnwrap(preview).isActive)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
        let capture = try owner.activateCapture()
        let calls = session.calls
        preview = nil
        XCTAssertEqual(session.calls, calls)
        try owner.releaseCapture(token: capture)
    }

    @MainActor
    func testPausedPreviewReleasesOnceAndLatePauseCannotReleaseCapture() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        let preview = PreviewAudioSession(owner: owner)
        let player = AVPlayer()
        try preview.begin(player: player)
        preview.endIfPaused()
        XCTAssertFalse(preview.isActive)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
        let calls = session.calls
        preview.endIfPaused()
        XCTAssertEqual(session.calls, calls)

        try preview.begin(player: player)
        let capture = try owner.activateCapture()
        let captureCalls = session.calls
        preview.endIfPaused()
        XCTAssertEqual(session.calls, captureCalls)
        try owner.releaseCapture(token: capture)
    }

    @MainActor
    func testInterruptedPreviewDoesNotReactivateAtInterruptionEnd() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        let preview = PreviewAudioSession(owner: owner)
        let player = AVPlayer()
        try preview.begin(player: player)
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue])
        XCTAssertFalse(preview.isActive)
        XCTAssertEqual(session.calls.last, .active(false, .notifyOthersOnDeactivation))
        let calls = session.calls
        NotificationCenter.default.post(name: AVAudioSession.interruptionNotification, object: nil,
            userInfo: [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue])
        XCTAssertEqual(session.calls, calls)
        XCTAssertThrowsError(try preview.play())
    }

    @MainActor
    func testLatePreviewTaskCannotUseNewForegroundLease() throws {
        let session = SessionDouble()
        let owner = AudioSessionOwner(session: session, record: { _, _ in })
        let preview = PreviewAudioSession(owner: owner)
        let player = AVPlayer()
        try preview.begin(player: player)
        let oldTaskLease = try preview.leaseToken()
        preview.end()
        try preview.begin(player: player)
        let calls = session.calls
        XCTAssertThrowsError(try preview.validate(oldTaskLease))
        XCTAssertNoThrow(try preview.validate())
        XCTAssertEqual(session.calls, calls)
        preview.end()
    }
}

private final class SessionDouble: ManagedAudioSession {
    enum Call: Equatable {
        case category(AVAudioSession.Category, AVAudioSession.Mode, AVAudioSession.CategoryOptions)
        case active(Bool, AVAudioSession.SetActiveOptions)
        case input
        case buffer(TimeInterval)
    }

    var reject: ((Call) -> Bool)?
    var delay = 0.0
    private let lock = NSLock()
    private var recorded: [Call] = []
    private var simultaneousCalls = 0
    private var peak = 0
    var calls: [Call] { lock.lock(); defer { lock.unlock() }; return recorded }
    var maximumConcurrentCalls: Int { lock.lock(); defer { lock.unlock() }; return peak }

    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     options: AVAudioSession.CategoryOptions) throws { try call(.category(category, mode, options)) }
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws { try call(.active(active, options)) }
    func setPreferredInput(_ input: AVAudioSessionPortDescription?) throws { try call(.input) }
    func setPreferredIOBufferDuration(_ duration: TimeInterval) throws { try call(.buffer(duration)) }

    private func call(_ value: Call) throws {
        lock.lock()
        recorded.append(value)
        simultaneousCalls += 1
        peak = max(peak, simultaneousCalls)
        lock.unlock()
        defer { lock.lock(); simultaneousCalls -= 1; lock.unlock() }
        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        if reject?(value) == true { throw NSError(domain: "AudioSessionOwnerTests", code: 1) }
    }
}
