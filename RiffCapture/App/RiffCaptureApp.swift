import SwiftUI

@main
struct RiffCaptureApp: App {
    var body: some Scene {
        WindowGroup {
            CaptureView()
                .tint(CapturePalette.accent)
                .preferredColorScheme(.dark)
        }
    }
}
