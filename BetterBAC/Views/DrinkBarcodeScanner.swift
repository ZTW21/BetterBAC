import AVFoundation
import SwiftUI
import Vision
import VisionKit

struct DrinkBarcodeScanner: View {
    let onScan: (DrinkBarcode) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var mode = Mode.checking
    @State private var digits = ""

    private enum Mode: Equatable {
        case checking, scanning, manual(String?), finished
    }

    var body: some View {
        NavigationStack {
            VStack {
                switch mode {
                case .checking:
                    ProgressView("Checking camera access…")
                case .scanning:
                    BarcodeCamera { code in
                        guard mode == .scanning else { return }
                        mode = .finished
                        onScan(code)
                    } onFailure: {
                        guard mode == .scanning else { return }
                        mode = .manual("The camera stopped scanning. Enter the barcode below.")
                    }
                    Text("Point the camera at one UPC-A or EAN barcode. A match in your log adds a drink automatically.")
                        .font(.subheadline)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal)
                    Button("Enter Barcode Manually") { mode = .manual(nil) }
                        .padding(.bottom)
                case .manual(let reason):
                    Form {
                        if let reason { Text(reason) }
                        Section {
                            TextField("Barcode digits", text: $digits)
                                .keyboardType(.numberPad)
                            let code = DrinkBarcode(rawValue: digits)
                            Button("Use Barcode") {
                                guard let code else { return }
                                mode = .finished
                                onScan(code)
                            }
                            .disabled(code == nil)
                            if digits.count >= 8 && code == nil {
                                Text("Check the digits against the barcode on the label.")
                                    .font(.caption).foregroundStyle(AppTheme.destructive)
                            }
                        } footer: {
                            Text("Enter all 8, 12 or 13 digits of an EAN or UPC-A code. A match in your log adds a drink automatically.")
                        }
                    }
                    .readableForm()
                    .scrollDismissesKeyboard(.interactively)
                case .finished:
                    EmptyView()
                }
            }
            .navigationTitle("Scan Barcode")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        mode = .finished
                        dismiss()
                    }
                }
            }
        }
        .interactiveDismissDisabled(mode == .scanning)
        .task {
            guard DataScannerViewController.isSupported else {
                mode = .manual("Scanning isn’t supported on this device. Enter the barcode below.")
                return
            }
            let allowed = await AVCaptureDevice.requestAccess(for: .video)
            guard !Task.isCancelled, mode == .checking else { return }
            guard allowed else {
                mode = .manual("Allow camera access in Settings to scan, or enter the barcode below.")
                return
            }
            mode = DataScannerViewController.isAvailable
                ? .scanning : .manual("The camera is unavailable. Enter the barcode below.")
        }
    }
}

private struct BarcodeCamera: UIViewControllerRepresentable {
    let onScan: (DrinkBarcode) -> Void
    let onFailure: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(camera: self) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.ean8, .ean13])],
            recognizesMultipleItems: false,
            isHighlightingEnabled: true
        )
        scanner.delegate = context.coordinator
        Task { @MainActor in
            guard scanner.delegate != nil else { return }
            do { try scanner.startScanning() }
            catch { onFailure() }
        }
        return scanner
    }

    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.delegate = nil
        scanner.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let camera: BarcodeCamera

        init(camera: BarcodeCamera) { self.camera = camera }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let item) in addedItems {
                guard let payload = item.payloadStringValue, let code = DrinkBarcode(rawValue: payload) else { continue }
                scanner.delegate = nil
                scanner.stopScanning()
                camera.onScan(code)
                return
            }
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            camera.onFailure()
        }
    }
}
