//
//  QrScannerView.swift
//  QSProbe
//
//  Android が出す Quick Share の QR をカメラで読み取る。
//
//  ## Android のカメラでは代用できない理由
//
//  `https://quickshare.google/qrcode` には GMS が App Link を登録しているので、
//  Android のカメラで読むと URL が文字列として見える前に Quick Share が
//  起動します。iOS には登録が無いため、こちらは素直に文字列として取れます。
//
//  ## 読み取れる形
//
//  Quick Share の QR は点描スタイル (モジュールが円で描かれ、互いに接して
//  いない) ですが、`AVCaptureMetadataOutput` はカメラ越しのぼけで隣接セルが
//  繋がるため問題なく読めます。静止画のスクリーンショットのほうがむしろ
//  輪郭がはっきりしすぎて読みにくい、という関係です。
//

import SwiftUI
import UIKit
import AVFoundation

// MARK: - シート

struct QrScannerSheet: View {

    /// 読み取れた文字列を返す。シートを閉じるのは呼び出し側。
    let onScanned: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var permissionDenied = false

    var body: some View {
        NavigationStack {
            ZStack {
                if permissionDenied {
                    deniedView
                } else {
                    QrScannerRepresentable { text in
                        onScanned(text)
                        dismiss()
                    }
                    .ignoresSafeArea(edges: .bottom)
                    overlay
                }
            }
            .navigationTitle("QR を読み取る")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }
                }
            }
            .task {
                switch AVCaptureDevice.authorizationStatus(for: .video) {
                case .authorized:
                    permissionDenied = false
                case .notDetermined:
                    permissionDenied = !(await AVCaptureDevice.requestAccess(for: .video))
                default:
                    permissionDenied = true
                }
            }
        }
    }

    private var overlay: some View {
        VStack {
            Spacer()
            Text("相手の Quick Share が出している QR に向けてください")
                .font(.footnote)
                .foregroundStyle(.white)
                .padding(10)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(.bottom, 32)
        }
    }

    private var deniedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "camera.fill")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("カメラを使えません")
                .font(.headline)
            Text("設定 → QSProbe からカメラを許可してください。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding()
    }
}

// MARK: - UIKit の橋渡し

private struct QrScannerRepresentable: UIViewControllerRepresentable {

    let onScanned: (String) -> Void

    func makeUIViewController(context: Context) -> QrScannerController {
        let controller = QrScannerController()
        controller.onScanned = onScanned
        return controller
    }

    func updateUIViewController(_ uiViewController: QrScannerController, context: Context) {}
}

final class QrScannerController: UIViewController,
                                 AVCaptureMetadataOutputObjectsDelegate {

    var onScanned: ((String) -> Void)?

    private let session = AVCaptureSession()
    private var preview: AVCaptureVideoPreviewLayer?
    /// 1 回読めたら止める。連続で発火させない。
    private var hasScanned = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        configure()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard !session.isRunning else { return }
        // start は同期で数百ミリ秒かかることがあるのでメインスレッドから外す。
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.startRunning()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard session.isRunning else { return }
        DispatchQueue.global(qos: .userInitiated).async { [session] in
            session.stopRunning()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview?.frame = view.bounds
    }

    private func configure() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            qlog(.error, "QR受信: カメラを開けません")
            return
        }
        session.addInput(input)

        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            qlog(.error, "QR受信: メタデータ出力を追加できません")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        // 対応する型を追加したあとでないと `.qr` を指定できない。
        output.metadataObjectTypes = [.qr]

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        preview = layer
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasScanned else { return }
        for object in metadataObjects {
            guard let readable = object as? AVMetadataMachineReadableCodeObject,
                  readable.type == .qr,
                  let text = readable.stringValue else { continue }
            hasScanned = true
            #if canImport(UIKit)
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            #endif
            onScanned?(text)
            return
        }
    }
}
