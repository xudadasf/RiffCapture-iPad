import AVFoundation
import SwiftUI
import UIKit

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession
    let freezesOrientation: Bool
    let orientationChanged: (AVCaptureVideoOrientation) -> Void

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.videoGravity = .resizeAspect
        view.previewLayer.session = session
        view.backgroundColor = .black
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {
        view.freezesOrientation = freezesOrientation
        view.orientationChanged = orientationChanged
        view.setNeedsLayout()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        var freezesOrientation = false
        var orientationChanged: ((AVCaptureVideoOrientation) -> Void)?
        private var lastOrientation: AVCaptureVideoOrientation?

        override func layoutSubviews() {
            super.layoutSubviews()
            guard !freezesOrientation, let connection = previewLayer.connection else { return }
            let orientation: AVCaptureVideoOrientation
            switch window?.windowScene?.interfaceOrientation {
            case .landscapeLeft: orientation = .landscapeLeft
            default: orientation = .landscapeRight
            }
            if connection.isVideoOrientationSupported { connection.videoOrientation = orientation }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
            if orientation != lastOrientation {
                lastOrientation = orientation
                orientationChanged?(orientation)
            }
        }
    }
}
