import AVFoundation
import XCTest
@testable import RiffCapture

final class RecordingMetronomeTests: XCTestCase {
    func testBarLoopsAtSelectedTempoWithFourClicksAndAccentedDownbeat() throws {
        for bpm in [30, 137, 300] {
            let bar = try RecordingMetronome.makeBar(bpm: bpm)
            let samples = try XCTUnwrap(bar.floatChannelData?[0])
            let rate = bar.format.sampleRate
            let interval = rate * 60 / Double(bpm)
            XCTAssertEqual(Double(bar.frameLength), interval * 4, accuracy: 0.5)

            var peaks: [Float] = []
            for beat in 0..<4 {
                let start = Int((Double(beat) * interval).rounded())
                let next = Int((Double(beat + 1) * interval).rounded())
                let soundEnd = start + Int(rate * 0.035)
                let click = UnsafeBufferPointer(start: samples + start, count: soundEnd - start)
                let silence = UnsafeBufferPointer(start: samples + soundEnd, count: next - soundEnd)
                let peak = click.map { abs($0) }.max() ?? 0
                XCTAssertGreaterThan(peak, 0.4)
                XCTAssertTrue(silence.allSatisfy { $0 == 0 })
                peaks.append(peak)
            }
            XCTAssertGreaterThan(peaks[0], peaks[1] * 1.5)
            XCTAssertEqual(peaks[1], peaks[2])
            XCTAssertEqual(peaks[2], peaks[3])
        }
    }

    func testRejectsOutOfRangeTempo() {
        for bpm in [0, 29, 301] {
            XCTAssertThrowsError(try RecordingMetronome.makeBar(bpm: bpm))
        }
    }
}
