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
    @Published var autoSaveToPhotos: Bool = false

    // Live View Monitor (USB PTP)
    @Published var isLiveViewActive: Bool = false
    @Published var liveViewFrame: UIImage?
    @Published var liveViewFPS: Int = 0
    @Published var liveViewStatus: String = "Chưa bật Live View"


    var onNewPhotoCaptured: ((UIImage, String) -> Void)?

    private var deviceBrowser: ICDeviceBrowser?
    private var activeCamera: ICCameraDevice?
    private var isCatalogReady: Bool = false
    private var knownFileNames: Set<String> = []
    private var knownPTPHandles: Set<UInt32> = []
    private var ptpInitialized: Bool = false
    private var ptpCommandMode: Int = 2 // 0 = op+params, 1 = op+tx+params, 2 = 12-byte PTP-USB container
    private var ptpTxID: UInt32 = 1
    private var isPollingBusy: Bool = false
    private var pollTimer: Timer?
    private let ciContext = CIContext()

    // Live View internal state
    private var liveViewStopRequested: Bool = false
    private var liveViewBusy: Bool = false
    private var liveViewHandle: UInt32 = 0x80000001
    private var liveViewProbeStage: Int = 0
    private var ptpOutDataUseContainer: Bool = false
    private var liveViewFrameCounter: Int = 0
    private var liveViewFPSTimestamp: Date = Date()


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
        liveViewStopRequested = true
        liveViewBusy = false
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
            self.isLiveViewActive = false
            self.liveViewFPS = 0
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

        DispatchQueue.main.async {
            self.debugLog = "Đang tải ảnh mới nhất từ X-T2..."
        }
        pollPTPObjects(forceLatest: true)
    }


    // MARK: - Fujifilm X-T2 USB PTP Live View Monitor

    func startLiveView() {
        guard let camera = activeCamera, isConnected else {
            DispatchQueue.main.async {
                self.liveViewStatus = "Hãy cắm cáp USB kết nối Fujifilm X-T2 trước."
            }
            return
        }
        if isLiveViewActive { return }

        liveViewStopRequested = false
        liveViewBusy = false
        liveViewHandle = 0x80000001
        liveViewProbeStage = 0
        liveViewFrameCounter = 0
        liveViewFPSTimestamp = Date()

        DispatchQueue.main.async {
            self.isLiveViewActive = true
            self.liveViewFPS = 0
            self.liveViewStatus = "Đang xin quyền điều khiển USB (0xD207)..."
            self.debugLog = "LV: Set 0xD207=2 (USB Priority)..."
        }

        // Step 1: Switch Fujifilm X-T2 PriorityMode (0xD207) to Host/USB (2)
        sendPTPSetPropUInt16(camera: camera, propCode: 0xD207, value: 0x0002) { [weak self] codeD207 in
            guard let self = self, !self.liveViewStopRequested else { return }
            DispatchQueue.main.async {
                self.debugLog = String(format: "0xD207=2 -> 0x%04X | bật 0xD168...", codeD207)
            }
            // Step 2: Set LiveView size (0xD174=2) & enable VideoOut/LiveView (0xD168=1)
            self.sendPTPSetPropUInt16(camera: camera, propCode: 0xD174, value: 0x0002) { _ in
                guard !self.liveViewStopRequested else { return }
                self.sendPTPSetPropUInt16(camera: camera, propCode: 0xD168, value: 0x0001) { codeD168 in
                    guard !self.liveViewStopRequested else { return }
                    DispatchQueue.main.async {
                        self.debugLog = String(format: "D207:0x%04X D168:0x%04X", codeD207, codeD168)
                    }
                    // Give X-T2 250ms to spin up liveview buffer 0x80000001
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.25) {
                        self.fetchNextLiveViewFrame(camera: camera)
                    }
                }
            }
        }
    }

    func stopLiveView() {
        liveViewStopRequested = true
        liveViewBusy = false
        if let camera = activeCamera, isConnected {
            // Turn off LiveView (0xD168=0) and ALWAYS restore PriorityModeCamera (0xD207=1) so body buttons unlock!
            sendPTPSetPropUInt16(camera: camera, propCode: 0xD168, value: 0x0000) { [weak self] _ in
                self?.sendPTPSetPropUInt16(camera: camera, propCode: 0xD207, value: 0x0001) { _ in }
            }
        }
        DispatchQueue.main.async {
            self.isLiveViewActive = false
            self.liveViewFPS = 0
            self.liveViewStatus = "Đã tắt Live View (đã trả nút về thân máy X-T2)."
            self.debugLog = "LV: Đã dừng • Trả 0xD207=1"
        }
    }

    func triggerRemoteShutter() {
        guard let camera = activeCamera, isConnected else { return }
        let wasLive = isLiveViewActive
        if wasLive {
            liveViewStopRequested = true
        }
        DispatchQueue.main.async {
            self.liveViewStatus = "Đang lấy nét & bấm chụp X-T2..."
            self.debugLog = "Shoot: 0xD207=2 -> 0xD208 -> 0x100E"
        }

        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + (wasLive ? 0.15 : 0.0)) { [weak self] in
            guard let self = self else { return }
            // Step 1: Ensure Host Priority (0xD207 = 2)
            self.sendPTPSetPropUInt16(camera: camera, propCode: 0xD207, value: 0x0002) { _ in
                // Step 2: Set Fujifilm ReleaseGesture (0xD208) = ReleaseShoot (0x0100)
                self.sendPTPSetPropUInt16(camera: camera, propCode: 0xD208, value: 0x0100) { codeD208 in
                    // Step 3: Trigger InitiateCapture (0x100E)
                    let cmd = self.makePTPCommand(opcode: 0x100E, params: [0x0, 0x0], mode: self.ptpCommandMode)
                    camera.requestSendPTPCommand(cmd, outData: nil) { [weak self] _, response, error in
                        guard let self = self else { return }
                        let code = self.parsePTPResponseCode(response)
                        // Release shutter button state (0xD208 = 0x0004 ReleaseNS1Off)
                        self.sendPTPSetPropUInt16(camera: camera, propCode: 0xD208, value: 0x0004) { _ in }

                        DispatchQueue.main.async {
                            if error == nil && code == 0x2001 {
                                self.liveViewStatus = "Đã chụp! Đang kéo ảnh về..."
                                self.debugLog = String(format: "Shoot OK (D208:0x%04X)", codeD208)
                            } else {
                                self.liveViewStatus = String(format: "Chụp trả mã 0x%04X (D208:0x%04X)", code, codeD208)
                                self.debugLog = String(format: "Shoot err 0x%04X / D208:0x%04X", code, codeD208)
                            }
                        }

                        // Pull captured photo after brief write delay, then restore LiveView or Camera priority
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
                            self.pollPTPObjects(forceLatest: false)
                            if wasLive {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                    self.startLiveView()
                                }
                            } else {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                                    self.sendPTPSetPropUInt16(camera: camera, propCode: 0xD207, value: 0x0001) { _ in }
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func makePTPDataContainer(opcode: UInt16, txID: UInt32, payload: Data) -> Data {
        var container = Data()
        var len = UInt32(12 + payload.count).littleEndian
        var type = UInt16(0x0002).littleEndian
        var op = opcode.littleEndian
        var tx = txID.littleEndian
        container.append(Data(bytes: &len, count: 4))
        container.append(Data(bytes: &type, count: 2))
        container.append(Data(bytes: &op, count: 2))
        container.append(Data(bytes: &tx, count: 4))
        container.append(payload)
        return container
    }

    private func sendPTPSetPropUInt16(
        camera: ICCameraDevice,
        propCode: UInt32,
        value: UInt16,
        allowRetryFormat: Bool = true,
        completion: @escaping (UInt16) -> Void
    ) {
        let cmd = makePTPCommand(opcode: 0x1016, params: [propCode], mode: ptpCommandMode)
        let currentTx = ptpTxID
        var leVal = value.littleEndian
        let rawPayload = Data(bytes: &leVal, count: 2)
        let outData = ptpOutDataUseContainer
            ? makePTPDataContainer(opcode: 0x1016, txID: currentTx, payload: rawPayload)
            : rawPayload

        camera.requestSendPTPCommand(cmd, outData: outData) { [weak self] _, response, error in
            guard let self = self else { completion(0); return }
            let code = self.parsePTPResponseCode(response)
            // If sending SetDevicePropValue failed, auto-toggle outData container wrapping once!
            if allowRetryFormat && (error != nil || (code != 0x2001 && code != 0x200A && code != 0x200F)) {
                self.ptpOutDataUseContainer.toggle()
                self.sendPTPSetPropUInt16(
                    camera: camera,
                    propCode: propCode,
                    value: value,
                    allowRetryFormat: false,
                    completion: completion
                )
                return
            }
            completion(code)
        }
    }

    private func fetchNextLiveViewFrame(camera: ICCameraDevice) {
        guard !liveViewStopRequested, isConnected, activeCamera == camera else {
            liveViewBusy = false
            return
        }
        guard !liveViewBusy else { return }
        liveViewBusy = true

        let handle = liveViewHandle
        let getCmd = makePTPCommand(opcode: 0x1009, params: [handle], mode: ptpCommandMode)
        camera.requestSendPTPCommand(getCmd, outData: nil) { [weak self] inData, response, error in
            guard let self = self else { return }
            self.liveViewBusy = false

            guard !self.liveViewStopRequested else { return }

            let respCode = self.parsePTPResponseCode(response)
            let payload = self.stripPTPDataContainerIfNeeded(inData, expectedOpcode: 0x1009)

            if error == nil, respCode == 0x2001, payload.count > 1000, let frame = self.decodeImage(from: payload) {
                self.liveViewFrameCounter += 1
                let now = Date()
                let elapsed = now.timeIntervalSince(self.liveViewFPSTimestamp)
                var updatedFPS: Int? = nil
                if elapsed >= 1.0 {
                    updatedFPS = max(1, Int(Double(self.liveViewFrameCounter) / elapsed))
                    self.liveViewFrameCounter = 0
                    self.liveViewFPSTimestamp = now
                }

                DispatchQueue.main.async {
                    self.liveViewFrame = frame
                    if let fps = updatedFPS {
                        self.liveViewFPS = fps
                        self.liveViewStatus = "Live View đang chạy (\(fps) FPS)"
                        self.debugLog = String(format: "LV OK #0x%08X • %d KB • %d FPS", handle, payload.count / 1024, fps)
                    }
                }

                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.02) { [weak self] in
                    self?.fetchNextLiveViewFrame(camera: camera)
                }
                return
            }

            self.advanceLiveViewProbe(camera: camera, lastRespCode: respCode, lastLen: payload.count)
        }
    }

    private func advanceLiveViewProbe(camera: ICCameraDevice, lastRespCode: UInt16, lastLen: Int) {
        liveViewProbeStage += 1
        DispatchQueue.main.async {
            self.debugLog = String(format: "LV probe #%d (0x%04X, %dB, wrap:%d)", self.liveViewProbeStage, lastRespCode, lastLen, self.ptpOutDataUseContainer ? 1 : 0)
        }

        switch liveViewProbeStage {
        case 1:
            // Re-assert Host Priority (0xD207 = 2) and LiveViewImageQuality (0xD173 = 1)
            sendPTPSetPropUInt16(camera: camera, propCode: 0xD207, value: 0x0002) { [weak self] c1 in
                self?.sendPTPSetPropUInt16(camera: camera, propCode: 0xD173, value: 0x0001) { _ in
                    DispatchQueue.main.async {
                        self?.debugLog = String(format: "Probe1 D207=0x%04X wrap=%d", c1, (self?.ptpOutDataUseContainer ?? false) ? 1 : 0)
                    }
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.15) {
                        self?.fetchNextLiveViewFrame(camera: camera)
                    }
                }
            }
        case 2:
            // Try GetObjectInfo(0x80000001) first (required by some Fuji firmwares before GetObject)
            let infoCmd = makePTPCommand(opcode: 0x1008, params: [0x80000001], mode: ptpCommandMode)
            camera.requestSendPTPCommand(infoCmd, outData: nil) { [weak self] _, resp, _ in
                let rc = self?.parsePTPResponseCode(resp) ?? 0
                DispatchQueue.main.async {
                    self?.debugLog = String(format: "Probe2 Info 0x80000001 -> 0x%04X", rc)
                }
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.12) {
                    self?.fetchNextLiveViewFrame(camera: camera)
                }
            }
        case 3:
            // Try enabling Fujifilm 0xD1B3 = 1 (LiveViewMode) and 0xD21C = 0
            sendPTPSetPropUInt16(camera: camera, propCode: 0xD1B3, value: 0x0001) { [weak self] c1 in
                self?.sendPTPSetPropUInt16(camera: camera, propCode: 0xD21C, value: 0x0000) { c2 in
                    DispatchQueue.main.async {
                        self?.debugLog = String(format: "Probe3 D1B3:0x%04X D21C:0x%04X", c1, c2)
                    }
                    DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.15) {
                        self?.fetchNextLiveViewFrame(camera: camera)
                    }
                }
            }
        case 4:
            // Query GetObjectHandles on Live storage (0x10000002)
            let handlesCmd = makePTPCommand(opcode: 0x1007, params: [0x10000002, 0x0, 0x0], mode: ptpCommandMode)
            camera.requestSendPTPCommand(handlesCmd, outData: nil) { [weak self] inData, resp, _ in
                guard let self = self else { return }
                let rc = self.parsePTPResponseCode(resp)
                let handles = self.parseUInt32Array(inData)
                if let firstLive = handles.first {
                    self.liveViewHandle = firstLive
                }
                DispatchQueue.main.async {
                    self.debugLog = String(format: "Probe4 LiveStore 0x%04X cnt=%d", rc, handles.count)
                }
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.15) {
                    self.fetchNextLiveViewFrame(camera: camera)
                }
            }
        default:
            if liveViewProbeStage >= 8 {
                DispatchQueue.main.async {
                    self.liveViewStatus = String(format: "X-T2 trả mã 0x%04X (chưa mở luồng Live View).", lastRespCode)
                }
                liveViewProbeStage = 1
            }
            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.fetchNextLiveViewFrame(camera: camera)
            }
        }
    }

    // MARK: - Polling for Fujifilm X-T2 USB PTP

    private func startPolling() {
        DispatchQueue.main.async {
            self.pollTimer?.invalidate()
            self.pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.pollTick()
            }
        }
    }

    private func pollTick() {
        guard let camera = activeCamera, isConnected, !isLiveViewActive else { return }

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

        pollPTPObjects(forceLatest: false)
    }

    private func makePTPCommand(opcode: UInt16, params: [UInt32], mode: Int) -> Data {
        var data = Data()
        switch mode {
        case 2:
            // Full 12-byte PTP-USB Command Container
            var len = UInt32(12 + params.count * 4).littleEndian
            var type = UInt16(0x0001).littleEndian
            var op = opcode.littleEndian
            ptpTxID &+= 1
            var tx = ptpTxID.littleEndian
            data.append(Data(bytes: &len, count: 4))
            data.append(Data(bytes: &type, count: 2))
            data.append(Data(bytes: &op, count: 2))
            data.append(Data(bytes: &tx, count: 4))
        case 1:
            // Opcode + TransactionID + Params
            var op = opcode.littleEndian
            ptpTxID &+= 1
            var tx = ptpTxID.littleEndian
            data.append(Data(bytes: &op, count: 2))
            data.append(Data(bytes: &tx, count: 4))
        default:
            // Compact Opcode + Params
            var op = opcode.littleEndian
            data.append(Data(bytes: &op, count: 2))
        }
        for p in params {
            var val = p.littleEndian
            data.append(Data(bytes: &val, count: 4))
        }
        return data
    }

    private func parsePTPResponseCode(_ response: Data) -> UInt16 {
        if response.count >= 8 {
            let containerType = response.withUnsafeBytes { raw in
                UInt16(littleEndian: raw.load(fromByteOffset: 4, as: UInt16.self))
            }
            if containerType == 0x0003 {
                return response.withUnsafeBytes { raw in
                    UInt16(littleEndian: raw.load(fromByteOffset: 6, as: UInt16.self))
                }
            }
        }
        guard response.count >= 2 else { return 0 }
        return response.withUnsafeBytes { raw in
            UInt16(littleEndian: raw.load(fromByteOffset: 0, as: UInt16.self))
        }
    }

    private func stripPTPDataContainerIfNeeded(_ data: Data, expectedOpcode: UInt16) -> Data {
        if data.count >= 12 {
            let containerType = data.withUnsafeBytes { raw in
                UInt16(littleEndian: raw.load(fromByteOffset: 4, as: UInt16.self))
            }
            let op = data.withUnsafeBytes { raw in
                UInt16(littleEndian: raw.load(fromByteOffset: 6, as: UInt16.self))
            }
            if containerType == 0x0002 && op == expectedOpcode {
                return data.subdata(in: 12..<data.count)
            }
        }
        return data
    }

    private func parseUInt32Array(_ rawData: Data) -> [UInt32] {
        let data = stripPTPDataContainerIfNeeded(rawData, expectedOpcode: 0x1007)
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
        // Query JPEG format (0x3801) first; fallback to all formats (0x0) if empty
        queryObjectHandles(camera: camera, formatCode: 0x3801, forceLatest: forceLatest)
    }

    private func queryObjectHandles(camera: ICCameraDevice, formatCode: UInt32, forceLatest: Bool) {
        let cmd = makePTPCommand(opcode: 0x1007, params: [0xFFFFFFFF, formatCode, 0x0], mode: ptpCommandMode)
        camera.requestSendPTPCommand(cmd, outData: nil) { [weak self] inData, response, error in
            guard let self = self else { return }
            let respCode = self.parsePTPResponseCode(response)

            if error != nil || respCode != 0x2001 {
                if !self.ptpInitialized && self.ptpCommandMode > 0 {
                    self.ptpCommandMode -= 1
                    self.queryObjectHandles(camera: camera, formatCode: formatCode, forceLatest: forceLatest)
                    return
                }
                self.isPollingBusy = false
                DispatchQueue.main.async {
                    let errStr = error?.localizedDescription ?? String(format: "0x%04X", respCode)
                    self.debugLog = "PTP 0x1007 (m\(self.ptpCommandMode)): \(errStr)"
                }
                return
            }

            let handles = self.parseUInt32Array(inData)
            if handles.isEmpty && formatCode == 0x3801 {
                // Retry with all formats (e.g. RAW-only .RAF)
                self.queryObjectHandles(camera: camera, formatCode: 0x0, forceLatest: forceLatest)
                return
            }

            if !self.ptpInitialized {
                self.ptpInitialized = true
                if !forceLatest {
                    self.knownPTPHandles = Set(handles)
                    self.isPollingBusy = false
                    DispatchQueue.main.async {
                        let tag = formatCode == 0x3801 ? "JPG" : "ALL"
                        self.debugLog = "PTP OK (m\(self.ptpCommandMode)/\(tag)) • Chờ chụp (\(handles.count) mục)"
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
                        self.debugLog = "PTP OK • Chưa thấy ảnh nào (\(handles.count) mục)"
                    }
                }
                return
            }

            for h in newHandles {
                self.knownPTPHandles.insert(h)
            }

            let isTetherBuffer = !forceLatest && handles.count <= 3
            self.fetchPTPObject(camera: camera, handle: targetHandle, deleteAfter: isTetherBuffer, tryMode: self.ptpCommandMode, triedModes: [])
        }
    }

    private func fetchPTPObject(camera: ICCameraDevice, handle: UInt32, deleteAfter: Bool, tryMode: Int, triedModes: [Int]) {
        DispatchQueue.main.async {
            self.statusText = String(format: "Đang tải ảnh từ X-T2 (#%08X)...", handle)
            self.debugLog = String(format: "GetObject m%d #0x%08X...", tryMode, handle)
        }

        let getCmd = makePTPCommand(opcode: 0x1009, params: [handle], mode: tryMode)
        camera.requestSendPTPCommand(getCmd, outData: nil) { [weak self] inData, response, error in
            guard let self = self else { return }

            let respCode = self.parsePTPResponseCode(response)
            let payload = self.stripPTPDataContainerIfNeeded(inData, expectedOpcode: 0x1009)

            // If failed or tiny payload (< 4 KB), automatically try the remaining PTP header modes
            if error != nil || respCode != 0x2001 || payload.count < 4096 {
                let nextTried = triedModes + [tryMode]
                if let nextMode = [2, 1, 0].first(where: { !nextTried.contains($0) }) {
                    self.fetchPTPObject(camera: camera, handle: handle, deleteAfter: deleteAfter, tryMode: nextMode, triedModes: nextTried)
                    return
                }
                self.isPollingBusy = false
                DispatchQueue.main.async {
                    self.statusText = String(format: "Chưa kéo được ảnh #0x%08X (mã 0x%04X, %d B).", handle, respCode, payload.count)
                    self.debugLog = String(format: "Fail m%d resp=0x%04X len=%dB", tryMode, respCode, payload.count)
                }
                return
            }

            // Lock in the working mode!
            self.ptpCommandMode = tryMode
            self.isPollingBusy = false

            let sizeMB = Double(payload.count) / (1024.0 * 1024.0)
            if let image = self.decodeImage(from: payload) {
                let name = String(format: "FUJI_%08X.JPG", handle)
                DispatchQueue.main.async {
                    self.receivedCount += 1
                    self.lastFileName = name
                    self.statusText = String(format: "Đã nhận ảnh mới (%.1f MB)", sizeMB)
                    self.debugLog = String(format: "OK m%d #0x%08X (%.1f MB)", tryMode, handle, sizeMB)
                    self.onNewPhotoCaptured?(image, name)
                }

                if deleteAfter {
                    let delCmd = self.makePTPCommand(opcode: 0x100B, params: [handle], mode: tryMode)
                    camera.requestSendPTPCommand(delCmd, outData: nil) { _, _, _ in }
                }
            } else {
                let headHex = payload.prefix(12).map { String(format: "%02X", $0) }.joined(separator: " ")
                DispatchQueue.main.async {
                    self.statusText = String(format: "Không giải mã được file (%.1f MB).", sizeMB)
                    self.debugLog = "Head: \(headHex)"
                }
            }
        }
    }

    // MARK: - Smart Decoder (JPEG + Fujifilm .RAF Embedded Full-Res JPEG + PTP Wrapper Fallback)

    private func decodeImage(from data: Data) -> UIImage? {
        if let direct = UIImage(data: data) {
            return direct
        }
        if let rafImage = extractFujifilmRAFJPEG(from: data) {
            return rafImage
        }
        if let scanned = extractEmbeddedJPEGByMarker(from: data) {
            return scanned
        }
        if let ciImage = CIImage(data: data),
           let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) {
            return UIImage(cgImage: cgImage)
        }
        return nil
    }

    private func extractFujifilmRAFJPEG(from data: Data) -> UIImage? {
        let magic = Data("FUJIFILMCCD-RAW ".utf8)
        guard let magicRange = data.range(of: magic, options: [], in: 0..<min(data.count, 1024)) else {
            return nil
        }
        let base = magicRange.lowerBound
        guard data.count >= base + 92 else { return nil }

        let jpegOffset = data.withUnsafeBytes { raw in
            Int(UInt32(bigEndian: raw.load(fromByteOffset: base + 84, as: UInt32.self)))
        }
        let jpegLength = data.withUnsafeBytes { raw in
            Int(UInt32(bigEndian: raw.load(fromByteOffset: base + 88, as: UInt32.self)))
        }

        let start = base + jpegOffset
        let end = start + jpegLength
        guard jpegLength > 1000, start >= base, end <= data.count else { return nil }

        let jpegData = data.subdata(in: start..<end)
        return UIImage(data: jpegData)
    }

    private func extractEmbeddedJPEGByMarker(from data: Data) -> UIImage? {
        let soi = Data([0xFF, 0xD8, 0xFF])
        let searchLimit = min(data.count, 262_144)
        guard let startRange = data.range(of: soi, options: [], in: 0..<searchLimit) else {
            return nil
        }
        let slice = data.subdata(in: startRange.lowerBound..<data.count)
        return UIImage(data: slice)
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
                    self.statusText = "Không giải mã được \(fileName)."
                }
            }
        }
    }
}

extension CameraTetherManager: ICDeviceBrowserDelegate {
    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice else { return }
        activeCamera = camera
        camera.delegate = self
        isCatalogReady = false
        ptpInitialized = false
        ptpCommandMode = 2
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
        pollPTPObjects(forceLatest: false)
    }
}
