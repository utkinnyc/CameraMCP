import CameraKit
import AVFoundation
import SwiftUI

/// Live view backed by an AVCaptureVideoPreviewLayer.
struct CameraPreview: UIViewRepresentable {
    let camera: CameraController

    final class PreviewView: UIView {
        var observation: NSKeyValueObservation?
        weak var camera: CameraController?
        private var lastSize: CGSize = .zero

        override func layoutSubviews() {
            super.layoutSubviews()
            guard bounds.size != lastSize else { return }
            lastSize = bounds.size
            Task { @MainActor [weak self] in self?.camera?.refreshRotation() }
        }

        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        v.camera = camera
        v.backgroundColor = .black
        v.previewLayer.videoGravity = .resizeAspectFill
        v.previewLayer.session = camera.session
        camera.previewLayer = v.previewLayer
        v.observation = v.previewLayer.observe(\.isPreviewing, options: [.initial, .new]) { [weak camera] layer, _ in
            Task { @MainActor in
                guard camera?.previewLayer === layer else { return }
                camera?.previewReady = layer.isPreviewing
            }
        }
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

/// Scans the Lab's pairing QR code (it encodes `http://<mac>:8360/?k=<key>`).
struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerController {
        let c = ScannerController()
        c.onCode = onCode
        return c
    }

    func updateUIViewController(_ vc: ScannerController, context: Context) {}

    final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var fired = false

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            guard let dev = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) else {
                let label = UILabel()
                label.text = "No camera available — paste the link instead."
                label.textColor = .lightGray
                label.font = .systemFont(ofSize: 14)
                label.textAlignment = .center
                label.numberOfLines = 0
                label.frame = view.bounds.insetBy(dx: 20, dy: 20)
                label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.addSubview(label)
                return
            }
            session.addInput(input)
            let out = AVCaptureMetadataOutput()
            if session.canAddOutput(out) {
                session.addOutput(out)
                out.setMetadataObjectsDelegate(self, queue: .main)
                out.metadataObjectTypes = [.qr]
            }
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            preview = layer
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { s.startRunning() }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            let s = session
            DispatchQueue.global(qos: .userInitiated).async { s.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !fired, let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            fired = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode?(code)
        }
    }
}
