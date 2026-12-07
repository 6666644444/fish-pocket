import AVFoundation
import UIKit
import VisionKit

@MainActor
final class MiniAppCodeScanner: UINavigationController, DataScannerViewControllerDelegate {
    enum Outcome {
        case found(text: String, format: String), closed, unavailable
    }

    private let scanner = DataScannerViewController(recognizedDataTypes: [.barcode()], qualityLevel: .balanced,
                                                     isHighlightingEnabled: true)
    private var completion: ((Outcome) -> Void)?

    static var supported: Bool { DataScannerViewController.isSupported }

    static func cameraAvailable() async -> Bool {
        guard supported else { return false }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: break
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .video) else { return false }
        default: return false
        }
        return DataScannerViewController.isAvailable
    }

    init(completion: @escaping (Outcome) -> Void) {
        self.completion = completion
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
        viewControllers = [scanner]
        scanner.delegate = self
        scanner.title = String(localized: "相机")
        scanner.navigationItem.leftBarButtonItem = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in
            self?.finish(.closed)
        })
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard completion != nil else { dismiss(animated: false); return }
        do { try scanner.startScanning() } catch { finish(.unavailable) }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        finish(.unavailable, dismissView: false)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
        finish(.unavailable)
    }

    func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
        for item in addedItems {
            guard case .barcode(let code) = item, let text = code.payloadStringValue, text.utf8.count <= 16_384 else { continue }
            let symbology = code.observation.symbology.rawValue
            let prefix = "VNBarcodeSymbology"
            let format = symbology.hasPrefix(prefix) ? String(symbology.dropFirst(prefix.count)) : symbology
            finish(.found(text: text, format: format.lowercased()))
            return
        }
    }

    func finish(_ outcome: Outcome, dismissView: Bool = true) {
        guard let completion else { return }
        self.completion = nil
        scanner.stopScanning()
        if dismissView, presentingViewController != nil, !isBeingPresented, !isBeingDismissed {
            dismiss(animated: true) { completion(outcome) }
        } else {
            completion(outcome)
        }
    }
}
