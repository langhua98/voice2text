import AVFoundation
import SwiftUI
import UIKit

/// App 内扫二维码：用 sheet 弹出，扫到 v2t:// 开头的就回调
struct ScannerSheet: View {
    var onFound: (URL) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                if let problem {
                    VStack(spacing: 16) {
                        Image(systemName: "camera.fill").font(.system(size: 40))
                        Text(problem).multilineTextAlignment(.center)
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("去设置") { UIApplication.shared.open(url) }
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .foregroundStyle(.white)
                    .padding()
                } else {
                    QRScannerView(
                        onCode: { s in
                            guard s.lowercased().hasPrefix("v2t://"), let url = URL(string: s) else { return }
                            dismiss()
                            onFound(url)
                        },
                        onProblem: { problem = $0 }
                    )
                    .ignoresSafeArea()
                    RoundedRectangle(cornerRadius: 20)
                        .stroke(.white.opacity(0.8), lineWidth: 3)
                        .frame(width: 240, height: 240)
                    VStack {
                        Spacer()
                        Text("对准电脑上的二维码")
                            .foregroundStyle(.white)
                            .padding(.bottom, 40)
                    }
                }
            }
            .navigationTitle("扫码连接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
    }
}

/// 把 AVCaptureSession 扫码包成 SwiftUI 视图
struct QRScannerView: UIViewControllerRepresentable {
    var onCode: (String) -> Void
    var onProblem: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let vc = QRScannerController()
        vc.onCode = onCode
        vc.onProblem = onProblem
        return vc
    }

    func updateUIViewController(_ vc: QRScannerController, context: Context) {
        vc.onCode = onCode
        vc.onProblem = onProblem
    }
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: (String) -> Void = { _ in }
    var onProblem: (String) -> Void = { _ in }

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "qr.session")
    private var preview: AVCaptureVideoPreviewLayer?
    private var configured = false
    private var found = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async {
                    if ok { self.configure() } else { self.onProblem("请到 设置 里允许使用「相机」，才能扫码") }
                }
            }
        default:
            onProblem("请到 设置 里允许使用「相机」，才能扫码")
        }
    }

    private func configure() {
        guard !configured else { return }
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onProblem("相机打不开")
            return
        }
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            onProblem("相机打不开")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer
        configured = true
        startRunning()
    }

    private func startRunning() {
        let s = session
        sessionQueue.async { if !s.isRunning { s.startRunning() } }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if configured { startRunning() }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        let s = session
        sessionQueue.async { if s.isRunning { s.stopRunning() } }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        guard !found else { return }
        for obj in metadataObjects {
            guard let code = obj as? AVMetadataMachineReadableCodeObject, code.type == .qr,
                  let s = code.stringValue, s.lowercased().hasPrefix("v2t://") else { continue }
            found = true
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            onCode(s)
            return
        }
    }
}
