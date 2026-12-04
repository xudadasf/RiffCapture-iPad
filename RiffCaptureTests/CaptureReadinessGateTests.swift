import XCTest
@testable import RiffCapture

final class CaptureReadinessGateTests: XCTestCase {
    func testAudioOnlyRequiresContinuousPCMAndDoesNotWaitForVideo() {
        var gate = CaptureReadinessGate(mode: .audioOnly)
        XCTAssertFalse(gate.isReady(at: 10))
        for time in [10.0, 10.1, 10.2] { gate.recordAudio(frames: 110, pts: time, hostTime: time) }
        XCTAssertTrue(gate.isReady(at: 10.2))
        XCTAssertEqual(gate.videoFrames, 0)
        XCTAssertNil(gate.stalledStream(at: 10.3))
        XCTAssertFalse(gate.isReady(at: 12))
        XCTAssertEqual(gate.stalledStream(at: 12), "音频输入")
    }

    func testPreferredInputRequestDoesNotCountAsActualRoute() {
        let wait = CaptureRouteWait(generation: 2, inputUID: "USB", deadline: 13)
        XCTAssertEqual(wait.evaluate(generation: 2, actualInputUID: "built-in", now: 10), .waiting)
        // Actual PCM format is checked after capture starts, not inferred from inactive I/O.
        XCTAssertEqual(wait.evaluate(generation: 2, actualInputUID: "USB", now: 11.2), .matched)
    }

    func testRouteWaitIsBoundedAndCancelledGenerationCannotBecomeReady() {
        let wait = CaptureRouteWait(generation: 2, inputUID: "USB", deadline: 13)
        XCTAssertEqual(wait.evaluate(generation: 2, actualInputUID: nil, now: 13), .timedOut)
        XCTAssertEqual(wait.evaluate(generation: 3, actualInputUID: "USB", now: 12), .cancelled)
    }

    func testReadyRequiresSustainedValidAudioAndVideoRatherThanSessionRunning() {
        var gate = CaptureReadinessGate()
        for index in 0..<3 { gate.recordVideo(pts: Double(index), hostTime: 10 + Double(index) * 0.06) }
        XCTAssertFalse(gate.isReady(at: 10.2))
        gate.recordAudio(frames: 480, pts: 0, hostTime: 10)
        XCTAssertFalse(gate.isReady(at: 10.2))
        gate.recordAudio(frames: 480, pts: 0.1, hostTime: 10.1)
        gate.recordAudio(frames: 480, pts: 0.2, hostTime: 10.2)
        XCTAssertTrue(gate.isReady(at: 10.2))
    }

    func testZeroFramesAndRepeatedTimestampsCannotFakeLiveAudio() {
        var gate = CaptureReadinessGate()
        gate.recordAudio(frames: 0, pts: 0, hostTime: 10)
        gate.recordAudio(frames: 480, pts: 1, hostTime: 10.1)
        gate.recordAudio(frames: 480, pts: 1, hostTime: 10.2)
        gate.recordAudio(frames: 480, pts: .nan, hostTime: 10.3)
        XCTAssertEqual(gate.audioCallbacks, 1)
        XCTAssertEqual(gate.audioFrames, 480)
        XCTAssertEqual(gate.lastAudioHostTime, 10.1)
    }

    func testBufferedBurstDoesNotSatisfySustainedArrival() {
        var gate = CaptureReadinessGate()
        for index in 0..<10 {
            gate.recordAudio(frames: 480, pts: Double(index) / 100, hostTime: 10)
            gate.recordVideo(pts: Double(index), hostTime: 10)
        }
        XCTAssertFalse(gate.isReady(at: 10))
    }

    func testStalledAudioAndVideoAreDetectedIndependently() {
        var gate = CaptureReadinessGate()
        gate.recordAudio(frames: 480, pts: 0, hostTime: 10)
        gate.recordVideo(pts: 0, hostTime: 10)
        XCTAssertNil(gate.stalledStream(at: 11))
        XCTAssertEqual(gate.stalledStream(at: 11.6), "音频输入")
        gate.recordAudio(frames: 480, pts: 2, hostTime: 11.6)
        XCTAssertEqual(gate.stalledStream(at: 11.6), "摄像头")
    }

    func testOldSamplesDoNotKeepReadyAfterStreamStops() {
        var gate = CaptureReadinessGate()
        for index in 0..<4 {
            gate.recordAudio(frames: 480, pts: Double(index), hostTime: 10 + Double(index) * 0.1)
            gate.recordVideo(pts: Double(index), hostTime: 10 + Double(index) * 0.1)
        }
        XCTAssertTrue(gate.isReady(at: 10.3))
        XCTAssertFalse(gate.isReady(at: 11.1))
    }

    func testResumingAfterGapNeedsFreshSustainedAudioAndVideo() {
        var gate = CaptureReadinessGate()
        for time in [10.0, 10.1, 10.2, 11.2] {
            gate.recordAudio(frames: 480, pts: time, hostTime: time)
            gate.recordVideo(pts: time, hostTime: time)
        }
        XCTAssertFalse(gate.isReady(at: 11.2))
        for time in [11.3, 11.4] { gate.recordVideo(pts: time, hostTime: time) }
        XCTAssertFalse(gate.isReady(at: 11.4))
        for time in [11.3, 11.4] { gate.recordAudio(frames: 480, pts: time, hostTime: time) }
        XCTAssertTrue(gate.isReady(at: 11.4))
    }
}
