import AVFoundation
import XCTest
@testable import RiffCapture

final class CaptureInputPolicyTests: XCTestCase {
    func testNativeUSBHasPriorityOverWiredCodecAndBuiltIn() {
        let ports: [(AVAudioSession.Port, String)] = [
            (.builtInMic, "Internal"), (.headsetMic, "USB Audio CODEC"), (.usbAudio, "Interface")
        ]
        XCTAssertEqual(CaptureInputPolicy.preferredIndex(for: .usb, in: ports), 2)
        XCTAssertEqual(CaptureInputPolicy.preferredIndex(for: .builtInMicrophone, in: ports), 0)
    }

    func testWiredUSBAudioCodecIsEligibleOnlyWithMatchingTypeAndName() {
        XCTAssertEqual(CaptureInputPolicy.preferredIndex(for: .usb, in: [
            (.headsetMic, "Headset Microphone"), (.headsetMic, "USB Audio CODEC")
        ]), 1)
        XCTAssertTrue(CaptureInputPolicy.isUSB(type: .lineIn, name: "usb AUDIO-codec"))
        XCTAssertTrue(CaptureInputPolicy.isUSB(type: .usbAudio, name: "Unnamed"))
        for type: AVAudioSession.Port in [.builtInMic, .bluetoothHFP, .headphones] {
            XCTAssertFalse(CaptureInputPolicy.isUSB(type: type, name: "USB Audio CODEC"))
        }
        for name in ["Headset Microphone", "USB headset", "Headset USB Audio CODEC", ""] {
            XCTAssertFalse(CaptureInputPolicy.isUSB(type: .headsetMic, name: name))
        }
        XCTAssertNil(CaptureInputPolicy.preferredIndex(for: .usb, in: [(.lineIn, "Line In"), (.builtInMic, "Mic")]))
    }
}
