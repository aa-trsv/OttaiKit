import AVFoundation
import OttaiKit
import SwiftUI
import VisionKit

/// Scanning only fills the setup field after the user confirms the detected ID.
struct OttaiBoxScanner: View {
    private enum Camera { case checking, ready, denied, unavailable }

    let onConfirm: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var camera = Camera.checking
    @State private var scan = OttaiCloudService.BoxScan.searching
    @State private var finished = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                switch camera {
                case .checking:
                    ProgressView()
                case .denied:
                    ContentUnavailableView(
                        "Camera Access Required", systemImage: "camera",
                        description: Text("Allow camera access in Settings or cancel and enter the sensor ID manually.")
                    )
                case .unavailable:
                    ContentUnavailableView(
                        "Scanner Unavailable", systemImage: "barcode.viewfinder",
                        description: Text("Cancel and enter the sensor ID from the box manually.")
                    )
                case .ready:
                    BoxCamera(scan: $scan) { camera = .unavailable }
                    scanResult.padding([.horizontal, .bottom])
                }
            }
            .navigationTitle(LocalizedString("Scan Sensor Box", comment: "Ottai scanner title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(LocalizedString("Cancel", comment: "Ottai scanner: cancel")) { dismiss() }
                }
            }
        }
        .task(id: scenePhase) {
            guard scenePhase == .active else {
                camera = .checking
                scan = .searching
                return
            }
            await checkCamera()
        }
    }

    @ViewBuilder private var scanResult: some View {
        switch scan {
        case .searching:
            Text(LocalizedString("Point the camera at the code on the sensor box.", comment: "Ottai scanner: aim"))
        case .unrecognized:
            Text(LocalizedString("No sensor ID in this code. Try another code on the box.", comment: "Ottai scanner: retry"))
        case .multiple:
            Text(LocalizedString("Several sensor IDs found. Show just one sensor box.", comment: "Ottai scanner: ambiguous"))
        case let .sensor(id):
            Button {
                guard !finished, scan == .sensor(id) else { return }
                finished = true
                onConfirm(id)
                dismiss()
            } label: {
                VStack {
                    Text(LocalizedString("Use Sensor ID", comment: "Ottai scanner: confirm ID"))
                    Text(verbatim: id).monospaced()
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    @MainActor private func checkCamera() async {
        guard DataScannerViewController.isSupported,
              let reason = Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") as? String,
              !reason.isEmpty else {
            camera = .unavailable
            return
        }
        if AVCaptureDevice.authorizationStatus(for: .video) == .notDetermined {
            _ = await AVCaptureDevice.requestAccess(for: .video)
        }
        guard !Task.isCancelled else { return }
        guard AVCaptureDevice.authorizationStatus(for: .video) == .authorized else {
            camera = .denied
            return
        }
        camera = DataScannerViewController.isAvailable ? .ready : .unavailable
    }
}

private struct BoxCamera: UIViewControllerRepresentable {
    @Binding var scan: OttaiCloudService.BoxScan
    let unavailable: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr, .dataMatrix, .code128, .pdf417, .aztec, .ean13])],
            recognizesMultipleItems: true,
            isHighFrameRateTrackingEnabled: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        context.coordinator.start(scanner)
        return scanner
    }

    func updateUIViewController(_: DataScannerViewController, context _: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.observation?.cancel()
        scanner.delegate = nil
        scanner.stopScanning()
    }

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let parent: BoxCamera
        var observation: Task<Void, Never>?

        init(parent: BoxCamera) { self.parent = parent }

        func start(_ scanner: DataScannerViewController) {
            observation = Task { [weak self, weak scanner] in
                guard let scanner, !Task.isCancelled else { return }
                do { try scanner.startScanning() }
                catch { self?.parent.unavailable()
                    return }
                for await items in scanner.recognizedItems {
                    guard let self, !Task.isCancelled else { return }
                    let labels = items.compactMap { item -> String? in
                        guard case let .barcode(code) = item else { return nil }
                        return code.payloadStringValue
                    }
                    let result = OttaiCloudService.BoxScan(labels: labels)
                    if result != parent.scan { parent.scan = result }
                }
            }
        }

        func dataScanner(
            _: DataScannerViewController,
            becameUnavailableWithError _: DataScannerViewController.ScanningUnavailable
        ) {
            observation?.cancel()
            parent.unavailable()
        }
    }
}
