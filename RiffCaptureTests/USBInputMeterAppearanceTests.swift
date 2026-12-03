import SwiftUI
import XCTest
@testable import RiffCapture

final class USBInputMeterAppearanceTests: XCTestCase {
    @MainActor
    func testStereoMeterAtRecordingPanelWidth() throws {
        let reading = USBInputMeterReading(leftDB: -18, rightDB: -9, leftPeakDB: -11, rightPeakDB: -3)
        let content = USBInputMeterDisplay(reading: reading)
            .frame(width: 264)
            .padding(10)
            .background(CapturePalette.raised)
            .environment(\.colorScheme, .dark)
        let renderer = ImageRenderer(content: content)
        renderer.scale = 3
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertEqual(image.size.width, 284, accuracy: 1)
        XCTAssertGreaterThan(image.size.height, 32)
        let attachment = XCTAttachment(data: try XCTUnwrap(image.pngData()), uniformTypeIdentifier: "public.png")
        attachment.name = "USB-input-meter-stereo"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
