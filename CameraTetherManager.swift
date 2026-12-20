import CoreImage
import Foundation
import ImageCaptureCore
import UIKit

final class CameraTetherManager: NSObject, ObservableObject {
    @Published var connectedCameraName: String?
    @Published var isConnected: Bool = false
    @Published var isScanning: Bool = false
    @Published var statusText: String = "Chưa kết nối máy ảnh. Cắm cáp USB để tự nhận."
    @Published var receivedCount: Int = 0
    @Published var lastFileName: String?
    @Published var autoApplyPreset: Bool = true
    @Published var autoSaveToPhotos: Bool = true

    var onNewPhotoCaptured: ((UIImage, String) -> Void)?

    private var deviceBrowser: ICDeviceBrowser?
    private var activeCamera: ICCameraDevice?
    private var isCatalogReady: Bool = false
    private var knownFileNames: Set<String> = []
    private let ciContext = CIContext()

    func startScanning() {
        stopScanning()
        let browser = ICDeviceBrowser()
        browser.delegate = self
        browser.start()
        deviceBrowser = browser
        DispatchQueue.main.async {
            self.isScanning = true
            self.statusText = "Đang tìm máy ảnh Fujifilm qua cáp USB..."
        }
    }

    func stopScanning() {
        if let camera = activeCamera {
            camera.requestCloseSession()
            camera.delegate = nil
            activeCamera = nil
        }
        deviceBrowser?.stop()
        deviceBrowser?.delegate = nil
        deviceBrowser = nil
        isCatalogReady = false
        knownFileNames.removeAll()
        DispatchQueue.main.async {
            self.isScanning = false
            self.isConnected = false
            self.connectedCameraName = nil
        }
    }

    func importLatestPhotoFromCamera() {
        guard let camera = activeCamera,
              let mediaFiles = camera.mediaFiles?.compactMap({ $0 as? ICCameraFile }),
              !mediaFiles.isEmpty else {
            DispatchQueue.main.async {
                self.statusText = "Không thấy ảnh trên máy ảnh hoặc chưa kết nối."
            }
            return
        }

        let imageFiles = mediaFiles.filter { isSupportedImageFile($0) }
        guard let latest = imageFiles.last else {
            DispatchQueue.main.async {
                self.statusText = "Không tìm thấy file ảnh JPEG/RAW trên máy ảnh."
            }
            return
        }
        downloadImageFile(latest)
    }

    private func isSupportedImageFile(_ file: ICCameraFile) -> Bool {
        let name = (file.name ?? "").lowercased()
        let supportedExts = [".jpg", ".jpeg", ".raf", ".png", ".heic", ".dng"]
        return supportedExts.contains { name.hasSuffix($0) }
    }

    private func downloadImageFile(_ file: ICCameraFile) {
        let fileName = file.name ?? "FUJI_PHOTO.JPG"
        let length = file.fileSize
        guard length > 0 else { return }

        DispatchQueue.main.async {
            self.statusText = "Đang nhận ảnh: \(fileName)..."
        }

        file.requestReadData(atOffset: 0, length: length) { [weak self] data, error in
            guard let self = self else { return }
            if let error = error {
                DispatchQueue.main.async {
                    self.statusText = "Lỗi đọc ảnh từ máy ảnh: \(error.localizedDescription)"
                }
                return
            }
            guard let data = data, !data.isEmpty else {
                DispatchQueue.main.async {
                    self.statusText = "Dữ liệu ảnh trống từ máy ảnh."
                }
                return
            }

            if let image = self.decodeImage(from: data) {
                DispatchQueue.main.async {
                    self.receivedCount += 1
                    self.lastFileName = fileName
                    self.statusText = "Đã nhận: \(fileName)"
                    self.onNewPhotoCaptured?(image, fileName)
                }
            } else {
                DispatchQueue.main.async {
                    self.statusText = "Không giải mã được định dạng file \(fileName). Hãy bật JPEG hoặc RAW+JPEG trên máy."
                }
            }
        }
    }

    private func decodeImage(from data: Data) -> UIImage? {
        if let direct = UIImage(data: data) {
            return direct
        }
        if let ciImage = CIImage(data: data),
           let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) {
            return UIImage(cgImage: cgImage)
        }
        return nil
    }
}

extension CameraTetherManager: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        activeCamera = camera
        camera.delegate = self
        isCatalogReady = false
        knownFileNames.removeAll()

        DispatchQueue.main.async {
            self.connectedCameraName = camera.name ?? "Máy ảnh USB"
            self.statusText = "Đang mở kết nối với \(camera.name ?? "máy ảnh")..."
        }
        camera.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if device == activeCamera {
            activeCamera = nil
            isCatalogReady = false
            knownFileNames.removeAll()
            DispatchQueue.main.async {
                self.isConnected = false
                self.connectedCameraName = nil
                self.statusText = "Đã ngắt kết nối máy ảnh."
            }
        }
    }
}

extension CameraTetherManager: ICCameraDeviceDelegate {
    func didRemove(_ device: ICDevice) {
        if device == activeCamera {
            activeCamera = nil
            DispatchQueue.main.async {
                self.isConnected = false
                self.connectedCameraName = nil
                self.statusText = "Máy ảnh đã ngắt kết nối."
            }
        }
    }

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        DispatchQueue.main.async {
            if let error = error {
                self.isConnected = false
                self.statusText = "Không mở được phiên USB: \(error.localizedDescription)"
            } else {
                self.isConnected = true
                self.connectedCameraName = device.name ?? "Fujifilm Camera"
                self.statusText = "Đã kết nối \(device.name ?? "máy ảnh"). Sẵn sàng nhận ảnh chụp!"
            }
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        DispatchQueue.main.async {
            self.isConnected = false
            self.statusText = "Phiên kết nối máy ảnh đã đóng."
        }
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        if let existing = device.mediaFiles?.compactMap({ $0.name }) {
            knownFileNames = Set(existing)
        }
        isCatalogReady = true
        DispatchQueue.main.async {
            self.isConnected = true
            self.statusText = "Sẵn sàng! Bấm chụp trên \(device.name ?? "Fujifilm X-T2") để tự nhận & áp màu."
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        let files = items.compactMap { $0 as? ICCameraFile }
        if !isCatalogReady {
            for f in files {
                if let name = f.name { knownFileNames.insert(name) }
            }
            return
        }

        // Prioritize JPEG if both JPEG + RAF arrive together from the same shot
        let newFiles = files.filter { file in
            guard let name = file.name else { return false }
            return !knownFileNames.contains(name) && isSupportedImageFile(file)
        }

        for file in newFiles {
            if let name = file.name { knownFileNames.insert(name) }
        }

        let jpegs = newFiles.filter { ($0.name ?? "").lowercased().hasSuffix(".jpg") || ($0.name ?? "").lowercased().hasSuffix(".jpeg") }
        let targetFiles = jpegs.isEmpty ? newFiles : jpegs

        for file in targetFiles {
            downloadImageFile(file)
        }
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable : Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {
        DispatchQueue.main.async {
            self.statusText = "Thiết bị đang bị khóa quyền truy cập USB."
        }
    }
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
}
