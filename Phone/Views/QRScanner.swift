import AVFoundation
import SwiftUI

/// A camera view that reports each different QR code it reads. Without a camera, or without permission, it says so and the manual field below it still works.
struct QRScanner: View {
    let found: (String) -> Void
    @State private var state = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        switch state {
        case _ where AVCaptureDevice.default(for: .video) == nil:
            ContentUnavailableView("No camera", systemImage: "camera.fill", description: Text("Paste the code below instead."))
        case .authorized: CameraPreview(found: found)
        case .notDetermined:
            Color.clear.task { _ = await AVCaptureDevice.requestAccess(for: .video); state = AVCaptureDevice.authorizationStatus(for: .video) }
        default:
            ContentUnavailableView("Camera is off", systemImage: "camera.fill", description: Text("Turn on the camera for Rick in Settings, or paste the code below."))
        }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let found: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(found: found) }
    func makeUIView(context: Context) -> PreviewView { let view = PreviewView(); context.coordinator.attach(to: view); return view }
    func updateUIView(_ view: PreviewView, context: Context) { context.coordinator.found = found }
    static func dismantleUIView(_ view: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            let angle: CGFloat = switch window?.windowScene?.interfaceOrientation {
            case .landscapeRight: 0
            case .landscapeLeft: 180
            case .portraitUpsideDown: 270
            default: 90
            }
            if let connection = preview.connection, connection.isVideoRotationAngleSupported(angle) { connection.videoRotationAngle = angle }
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        var found: (String) -> Void
        private let session = AVCaptureSession()
        private var last: String?

        init(found: @escaping (String) -> Void) { self.found = found }

        func attach(to view: PreviewView) {
            view.preview.session = session
            view.preview.videoGravity = .resizeAspectFill
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input) else { return }
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else { return }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            DispatchQueue.global(qos: .userInitiated).async { [session] in session.startRunning() }
        }

        func stop() { DispatchQueue.global(qos: .userInitiated).async { [session] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, text != last else { return }
            last = text
            found(text)
        }
    }
}
