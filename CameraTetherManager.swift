import CoreImage
import Foundation
import ImageCaptureCore
import UIKit

final class CameraTetherManager: NSObject, ObservableObject {
    @Published var connectedCameraName: String?
    @Published var isConnected: Bool = false
    @Published var isScanning: Bool = false
    @Published var statusText: String = "Chưa kết nối máy ảnh. Cắm cáp USB để tự nhận."
    @Published var debugLog: String = "Chờ kết nối USB..."
    @Published var receivedCount: Int = 0
    @Published var lastFileName: String?
    @Published var autoApplyPreset: Bool = true
    @Published var autoSaveToPhotos: Bool = true

    var onNewPhotoCaptured: ((UIImage, String) -> Void)?

    private var deviceBrowser: ICDeviceBrowser?
    private var activeCamera: ICCameraDevice?
    private var isCatalogReady: Bool = false
    private var knownFileNames: Set<String> = []
    private var knownPTPHandles: Set<UInt32> = []
    private var ptpInitialized: Bool = false
    private var ptpUsesTxHeader: Bool = false
    private var isPollingBusy: Bool = false
    private var pollTimer: Timer?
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
            self.debugLog = "Đang quét cổng USB..."
        }
    }

    func stopScanning() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let camera = activeCamera {
            camera.requestCloseSession()
            camera.delegate = nil
            activeCamera = nil
        }
        deviceBrowser?.stop()
        deviceBrowser?.delegate = nil
        deviceBrowser = nil
        isCatalogReady = false
        ptpInitialized = false
        isPollingBusy = false
        knownFileNames.removeAll()
        knownPTPHandles.removeAll()
        DispatchQueue.main.async {
            self.isScanning = false
            self.isConnected = false
            self.connectedCameraName = nil
        }
    }

    func importLatestPhotoFromCamera() {
        guard let camera = activeCamera else {
            DispatchQueue.main.async {
                self.statusText = "Chưa kết nối máy ảnh."
            }
            return
        }

        if let mediaFiles = camera.mediaFiles?.compactMap({ $0 as? ICCameraFile }),
           let latest = mediaFiles.filter({ isSupportedImageFile($0) }).last {
            downloadImageFile(latest)
            return
        }

        // Fallback: force PTP handle check for Tether mode (SDRAM buffer)
        DispatchQueue.main.async {
            self.debugLog = "Đang kiểm tra bộ đệm PTP của X-T2..."
        }
        pollPTPObjects(forceLatest: true)
    }

    // MARK: - Polling for Fujifilm USB Tether Mode (PTP SDRAM buffer + mediaFiles)

    private func startPolling() {
        DispatchQueue.main.async {
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
                self?.pollTick()
            }
        }
    }

    private func pollTick() {
        guard let camera = activeCamera, isConnected else { return }

        // 1. Check standard ImageCaptureCore mediaFiles list for any newly added file
        if isCatalogReady, let files = camera.mediaFiles?.compactMap({ $0 as? ICCameraFile }) {
            let newFiles = files.filter { file in
                guard let name = file.name else { return false }
                return !knownFileNames.contains(name) && isSupportedImageFile(file)
            }
            if !newFiles.isEmpty {
                for f in newFiles {
                    if let name = f.name { knownFileNames.insert(name) }
                }
                let jpegs = newFiles.filter { isJPEG($0.name ?? "") }
                for target in (jpegs.isEmpty ? newFiles : jpegs) {
                    downloadImageFile(target)
                }
                return
            }
        }

        // 2. Poll Fujifilm PTP ObjectHandles (0x1007) for USB Tether SDRAM buffer
        pollPTPObjects(forceLatest: false)
    }

    private func makePTPCommand(opcode: UInt16, params: [UInt32], includeTxHeader: Bool) -> Data {
        var data = Data()
        var op = opcode.littleEndian
        data.append(Data(bytes: &op, count: 2))
        if includeTxHeader {
            var tx: UInt32 = 0
            data.append(Data(bytes: &tx, count: 4))
        }
        for p in params {
            var val = p.littleEndian
            data.append(Data(bytes: &val, count: 4))
        }
        return data
    }

    private func parsePTPResponseCode(_ response: Data) -> UInt16 {
        guard response.count >= 2 else { return 0 }
        return response.withUnsafeBytes { ptr in
            UInt16(littleEndian: ptr.load(as: UInt16.self))
        }
    }

    private func parseUInt32Array(_ data: Data) -> [UInt32] {
        guard data.count >= 4 else { return [] }
        return data.withUnsafeBytes { raw in
            let count = Int(UInt32(littleEndian: raw.load(fromByteOffset: 0, as: UInt32.self)))
            let maxCount = min(count, (data.count - 4) / 4)
            guard maxCount > 0 else { return [] }
            var result: [UInt32] = []
            result.reserveCapacity(maxCount)
            for i in 0..<maxCount {
                let val = UInt32(littleEndian: raw.load(fromByteOffset: 4 + i * 4, as: UInt32.self))
                result.append(val)
            }
            return result
        }
    }

    private func pollPTPObjects(forceLatest: Bool) {
        guard let camera = activeCamera, !isPollingBusy else { return }
        isPollingBusy = true

        // PTP 0x1007 GetObjectHandles(StorageID: 0xFFFFFFFF, Format: 0x0, Parent: 0x0)
        let cmd = makePTPCommand(opcode: 0x1007, params: [0xFFFFFFFF, 0x0, 0x0], includeTxHeader: ptpUsesTxHeader)
        camera.requestSendPTPCommand(cmd, outData: nil) { [weak self] inData, response, error in
            guard let self = self else { return }
            let respCode = self.parsePTPResponseCode(response)

            if error != nil || (respCode != 0x2001 && !self.ptpInitialized) {
                // Retry once with alternate PTP header format if not yet initialized
                if !self.ptpInitialized && !self.ptpUsesTxHeader {
                    self.ptpUsesTxHeader = true
                    self.isPollingBusy = false
                    self.pollPTPObjects(forceLatest: forceLatest)
                    return
                }
                self.isPollingBusy = false
                DispatchQueue.main.async {
                    let errStr = error?.localizedDescription ?? String(format: "0x%04X", respCode)
                    self.debugLog = "PTP 0x1007: \(errStr) | media: \(camera.mediaFiles?.count ?? 0)"
                }
                return
            }

            let handles = self.parseUInt32Array(inData)
            if !self.ptpInitialized {
                self.ptpInitialized = true
                // If there are many handles (SD card), mark them as existing;
                // if only 1-2 handles in Tether SDRAM buffer, allow fetching on forceLatest
                if !forceLatest {
                    self.knownPTPHandles = Set(handles)
                    self.isPollingBusy = false
                    DispatchQueue.main.async {
                        self.debugLog = "PTP OK • Đang chờ chụp (\(handles.count) mục sẵn có)"
                    }
                    return
                }
            }

            let newHandles: [UInt32]
            if forceLatest {
                newHandles = handles.last.map { [$0] } ?? []
            } else {
                newHandles = handles.filter { !self.knownPTPHandles.contains($0) }
            }

            guard let targetHandle = newHandles.last else {
                self.isPollingBusy = false
                if forceLatest {
                    DispatchQueue.main.async {
                        self.debugLog = "PTP OK • Bộ đệm X-T2 chưa có ảnh mới (0 mục)."
                    }
                }
                return
            }

            for h in newHandles {
                self.knownPTPHandles.insert(h)
            }

            self.fetchPTPObject(camera: camera, handle: targetHandle, deleteAfter: !forceLatest)
        }
    }

    private func fetchPTPObject(camera: ICCameraDevice, handle: UInt32, deleteAfter: Bool) {
        DispatchQueue.main.async {
            self.statusText = String(format: "Đang tải ảnh từ X-T2 (#%08X)...", handle)
            self.debugLog = String(format: "PTP GetObject 0x%08X...", handle)
        }

        // PTP 0x1009 GetObject(ObjectHandle)
        let getCmd = makePTPCommand(opcode: 0x1009, params: [handle], includeTxHeader: ptpUsesTxHeader)
        camera.requestSendPTPCommand(getCmd, outData: nil) { [weak self] inData, response, error in
            guard let self = self else { return }
            defer { self.isPollingBusy = false }

            if let error = error {
                DispatchQueue.main.async {
                    self.statusText = "Lỗi tải ảnh PTP: \(error.localizedDescription)"
                    self.debugLog = "GetObject err: \(error.localizedDescription)"
                }
                return
            }

            guard !inData.isEmpty else {
                DispatchQueue.main.async {
                    self.debugLog = String(format: "GetObject 0x%08X rỗng (resp 0x%04X)", handle, self.parsePTPResponseCode(response))
                }
                return
            }

            let sizeMB = Double(inData.count) / (1024.0 * 1024.0)
            if let image = self.decodeImage(from: inData) {
                let name = String(format: "FUJI_%08X.JPG", handle)
                DispatchQueue.main.async {
                    self.receivedCount += 1
                    self.lastFileName = name
                    self.statusText = String(format: "Đã nhận ảnh mới (%.1f MB)", sizeMB)
                    self.debugLog = String(format: "Nhận OK #0x%08X (%.1f MB)", handle, sizeMB)
                    self.onNewPhotoCaptured?(image, name)
                }

                // Clear Fuji SDRAM buffer (DeleteObject 0x100B) so X-T2 stays ready for next shots
                if deleteAfter {
                    let delCmd = self.makePTPCommand(opcode: 0x100B, params: [handle], includeTxHeader: self.ptpUsesTxHeader)
                    camera.requestSendPTPCommand(delCmd, outData: nil) { _, _, _ in }
                }
            } else {
                DispatchQueue.main.async {
                    self.statusText = "Nhận được file nhưng không đọc được định dạng (hãy chọn JPEG hoặc RAW+JPEG trên X-T2)."
                    self.debugLog = String(format: "Không giải mã được %.1f MB (#0x%08X)", sizeMB, handle)
                }
            }
        }
    }

    // MARK: - Standard ICCameraFile Download

    private func isJPEG(_ name: String) -> Bool {
        let lower = name.lowercased()
        return lower.hasSuffix(".jpg") || lower.hasSuffix(".jpeg")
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
                    self.statusText = "Lỗi đọc ảnh: \(error.localizedDescription)"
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
                    self.debugLog = "File OK: \(fileName)"
                    self.onNewPhotoCaptured?(image, fileName)
                }
            } else {
                DispatchQueue.main.async {
                    self.statusText = "Không giải mã được \(fileName). Hãy bật JPEG hoặc RAW+JPEG trên máy."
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
        ptpInitialized = false
        knownFileNames.removeAll()
        knownPTPHandles.removeAll()

        DispatchQueue.main.async {
            self.connectedCameraName = camera.name ?? "Máy ảnh USB"
            self.statusText = "Đang mở kết nối với \(camera.name ?? "máy ảnh")..."
            self.debugLog = "Phát hiện USB: \(camera.name ?? "Camera")"
        }
        camera.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if device == activeCamera {
            pollTimer?.invalidate()
            pollTimer = nil
            activeCamera = nil
            isCatalogReady = false
            ptpInitialized = false
            knownFileNames.removeAll()
            knownPTPHandles.removeAll()
            DispatchQueue.main.async {
                self.isConnected = false
                self.connectedCameraName = nil
                self.statusText = "Đã ngắt kết nối máy ảnh."
                self.debugLog = "USB đã ngắt."
            }
        }
    }
}

extension CameraTetherManager: ICCameraDeviceDelegate {
    func didRemove(_ device: ICDevice) {
        if device == activeCamera {
            pollTimer?.invalidate()
            pollTimer = nil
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
                self.debugLog = "Session err: \(error.localizedDescription)"
            } else {
                self.isConnected = true
                self.connectedCameraName = device.name ?? "Fujifilm Camera"
                self.statusText = "Đã kết nối \(device.name ?? "máy ảnh"). Sẵn sàng nhận ảnh chụp!"
                self.startPolling()
            }
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        pollTimer?.invalidate()
        pollTimer = nil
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
            self.statusText = "Sẵn sàng! Bấm chụp trên \(device.name ?? "X-T2") để tự nhận & áp màu."
            self.startPolling()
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

        let newFiles = files.filter { file in
            guard let name = file.name else { return false }
            return !knownFileNames.contains(name) && isSupportedImageFile(file)
        }
        for file in newFiles {
            if let name = file.name { knownFileNames.insert(name) }
        }

        let jpegs = newFiles.filter { isJPEG($0.name ?? "") }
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

    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {
        let hex = eventData.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
        DispatchQueue.main.async {
            self.debugLog = "PTP Event: \(hex)"
        }
        // Trigger immediate PTP object check whenever X-T2 sends an event
        pollPTPObjects(forceLatest: false)
    }
}
