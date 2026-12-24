import CoreImage
import CoreImage.CIFilterBuiltins
import Darwin
import Foundation
import Network
import UIKit

struct NetworkEndpointOption: Identifiable, Equatable {
    let id: String
    let label: String
    let ip: String
}

final class LocalPhotoServer: ObservableObject {
    @Published var isRunning: Bool = false
    @Published var port: UInt16 = 8080
    @Published var availableEndpoints: [NetworkEndpointOption] = []
    @Published var selectedEndpointID: String = ""
    @Published var statusText: String = "Chưa bật chia sẻ QR"
    @Published var clientVisitCount: Int = 0
    @Published var shareOnlySelected: Bool = false

    private var listener: NWListener?
    private let serverQueue = DispatchQueue(label: "com.internal.luatether.httpserver", qos: .userInitiated)
    private let lock = NSLock()
    private var sharedPhotos: [CapturedPhoto] = []

    var shareURLString: String? {
        guard isRunning else { return nil }
        let chosen = availableEndpoints.first { $0.id == selectedEndpointID } ?? availableEndpoints.first
        guard let ip = chosen?.ip, !ip.isEmpty else { return nil }
        return "http://\(ip):\(port)"
    }

    func updatePhotos(_ photos: [CapturedPhoto]) {
        lock.lock()
        sharedPhotos = photos
        lock.unlock()
    }

    func refreshNetworkInterfaces() {
        let found = Self.detectLocalIPv4Endpoints()
        DispatchQueue.main.async {
            self.availableEndpoints = found
            if !found.contains(where: { $0.id == self.selectedEndpointID }) {
                self.selectedEndpointID = found.first?.id ?? ""
            }
        }
    }

    func start(photos: [CapturedPhoto]) {
        updatePhotos(photos)
        refreshNetworkInterfaces()

        if isRunning { return }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwPort = NWEndpoint.Port(rawValue: 8080) ?? .any
            let newListener = try NWListener(using: params, on: nwPort)

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    switch state {
                    case .ready:
                        self.port = newListener.port?.rawValue ?? 8080
                        self.isRunning = true
                        self.refreshNetworkInterfaces()
                        self.statusText = "Đang phát QR trên cổng \(self.port)"
                    case .failed(let err):
                        self.isRunning = false
                        self.statusText = "Lỗi máy chủ: \(err.localizedDescription)"
                    case .cancelled:
                        self.isRunning = false
                        self.statusText = "Đã tắt chia sẻ QR"
                    default:
                        break
                    }
                }
            }

            newListener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }

            listener = newListener
            newListener.start(queue: serverQueue)
        } catch {
            DispatchQueue.main.async {
                self.isRunning = false
                self.statusText = "Không thể mở cổng chia sẻ: \(error.localizedDescription)"
            }
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        DispatchQueue.main.async {
            self.isRunning = false
            self.statusText = "Đã tắt chia sẻ QR"
        }
    }

    // MARK: - QR Code Generator

    static func generateQRCodeImage(from text: String) -> UIImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: - Wi-Fi & Personal Hotspot IPv4 Detection

    static func detectLocalIPv4Endpoints() -> [NetworkEndpointOption] {
        var results: [NetworkEndpointOption] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return results }
        defer { freeifaddrs(ifaddr) }

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isRunning = (flags & IFF_RUNNING) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0

            if isUp && isRunning && !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: current.pointee.ifa_name)
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = String(cString: hostBuf)
                    if name == "en0" {
                        results.append(NetworkEndpointOption(id: "wifi-\(ip)", label: "Wi-Fi (\(ip))", ip: ip))
                    } else if name.hasPrefix("bridge") {
                        results.append(NetworkEndpointOption(id: "hotspot-\(ip)", label: "Điểm phát sóng iPhone (\(ip))", ip: ip))
                    } else if name.hasPrefix("en") {
                        results.append(NetworkEndpointOption(id: "\(name)-\(ip)", label: "Mạng \(name) (\(ip))", ip: ip))
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }

        // Prioritize Wi-Fi (en0) then Personal Hotspot (bridge100)
        results.sort { a, b in
            let rankA = a.id.hasPrefix("wifi") ? 0 : (a.id.hasPrefix("hotspot") ? 1 : 2)
            let rankB = b.id.hasPrefix("wifi") ? 0 : (b.id.hasPrefix("hotspot") ? 1 : 2)
            return rankA < rankB
        }
        return results
    }

    // MARK: - HTTP Connection Handling

    private func handleConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 32_768) { [weak self] data, _, _, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            if error != nil || data == nil {
                connection.cancel()
                return
            }
            guard let reqData = data,
                  let reqStr = String(data: reqData, encoding: .utf8),
                  let firstLine = reqStr.components(separatedBy: "\r\n").first else {
                connection.cancel()
                return
            }

            let tokens = firstLine.components(separatedBy: " ")
            guard tokens.count >= 2 else {
                connection.cancel()
                return
            }
            let rawPath = tokens[1]
            self.routeRequest(rawPath: rawPath, connection: connection)
        }
    }

    private func snapshotPhotos() -> [CapturedPhoto] {
        lock.lock()
        let copy = sharedPhotos
        lock.unlock()
        return copy
    }

    private func routeRequest(rawPath: String, connection: NWConnection) {
        let comps = URLComponents(string: "http://localhost\(rawPath)")
        let path = comps?.path ?? "/"

        if path == "/" || path == "/index.html" {
            DispatchQueue.main.async {
                self.clientVisitCount += 1
            }
            let html = Self.clientGalleryHTML
            sendResponse(
                connection: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(html.utf8)
            )
            return
        }

        if path == "/api/photos" {
            let list = snapshotPhotos()
            let jsonItems: [[String: Any]] = list.enumerated().map { idx, p in
                [
                    "id": p.id.uuidString,
                    "index": idx + 1,
                    "name": p.metadata.fileName,
                    "summary": p.metadata.quickSummary,
                    "camera": p.metadata.cameraModel,
                    "lens": p.metadata.lensModel,
                    "resolution": p.metadata.resolutionText,
                    "size": p.metadata.fileSizeText,
                    "date": p.metadata.captureDateText,
                    "thumbUrl": "/thumb/\(p.id.uuidString)",
                    "fullUrl": "/photo/\(p.id.uuidString)",
                    "downloadUrl": "/download/\(p.id.uuidString)"
                ]
            }
            let payload: [String: Any] = [
                "count": list.count,
                "photos": jsonItems
            ]
            let body = (try? JSONSerialization.data(withJSONObject: payload, options: [])) ?? Data("{\"count\":0,\"photos\":[]}".utf8)
            sendResponse(
                connection: connection,
                status: "200 OK",
                contentType: "application/json; charset=utf-8",
                extraHeaders: ["Cache-Control": "no-store"],
                body: body
            )
            return
        }

        if path.hasPrefix("/thumb/") {
            let idStr = String(path.dropFirst("/thumb/".count))
            if let photo = snapshotPhotos().first(where: { $0.id.uuidString == idStr }),
               let jpg = photo.thumbnail.jpegData(compressionQuality: 0.78) {
                sendResponse(
                    connection: connection,
                    status: "200 OK",
                    contentType: "image/jpeg",
                    extraHeaders: ["Cache-Control": "public, max-age=3600"],
                    body: jpg
                )
            } else {
                sendNotFound(connection: connection)
            }
            return
        }

        if path.hasPrefix("/photo/") {
            let idStr = String(path.dropFirst("/photo/".count))
            if let photo = snapshotPhotos().first(where: { $0.id.uuidString == idStr }),
               let jpg = photo.rawData ?? photo.image.jpegData(compressionQuality: 0.94) {
                sendResponse(
                    connection: connection,
                    status: "200 OK",
                    contentType: "image/jpeg",
                    extraHeaders: ["Cache-Control": "public, max-age=3600"],
                    body: jpg
                )
            } else {
                sendNotFound(connection: connection)
            }
            return
        }

        if path.hasPrefix("/download/") {
            let idStr = String(path.dropFirst("/download/".count))
            if let photo = snapshotPhotos().first(where: { $0.id.uuidString == idStr }),
               let jpg = photo.rawData ?? photo.image.jpegData(compressionQuality: 0.96) {
                let safeName = Self.sanitizedDownloadName(photo.metadata.fileName)
                sendResponse(
                    connection: connection,
                    status: "200 OK",
                    contentType: "image/jpeg",
                    extraHeaders: [
                        "Content-Disposition": "attachment; filename=\"\(safeName)\""
                    ],
                    body: jpg
                )
            } else {
                sendNotFound(connection: connection)
            }
            return
        }

        if path == "/download-zip" {
            let idsParam = comps?.queryItems?.first(where: { $0.name == "ids" })?.value ?? ""
            let idSet = Set(idsParam.components(separatedBy: ",").filter { !$0.isEmpty })
            let all = snapshotPhotos()
            let targets = idSet.isEmpty ? all : all.filter { idSet.contains($0.id.uuidString) }
            guard !targets.isEmpty else {
                sendNotFound(connection: connection)
                return
            }

            var entries: [(name: String, data: Data)] = []
            var usedNames: Set<String> = []
            for (idx, p) in targets.enumerated() {
                guard let data = p.rawData ?? p.image.jpegData(compressionQuality: 0.95) else { continue }
                var baseName = Self.sanitizedDownloadName(p.metadata.fileName)
                if usedNames.contains(baseName) {
                    baseName = "\(idx + 1)_\(baseName)"
                }
                usedNames.insert(baseName)
                entries.append((name: baseName, data: data))
            }

            let zipData = Self.buildUncompressedZIP(entries: entries)
            sendResponse(
                connection: connection,
                status: "200 OK",
                contentType: "application/zip",
                extraHeaders: [
                    "Content-Disposition": "attachment; filename=\"LuaTether_\(entries.count)_anh.zip\""
                ],
                body: zipData
            )
            return
        }

        sendNotFound(connection: connection)
    }

    private func sendNotFound(connection: NWConnection) {
        sendResponse(
            connection: connection,
            status: "404 Not Found",
            contentType: "text/plain; charset=utf-8",
            body: Data("Not Found".utf8)
        )
    }

    private func sendResponse(
        connection: NWConnection,
        status: String,
        contentType: String,
        extraHeaders: [String: String] = [:],
        body: Data
    ) {
        var header = "HTTP/1.1 \(status)\r\n"
        header += "Content-Type: \(contentType)\r\n"
        header += "Content-Length: \(body.count)\r\n"
        header += "Connection: close\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "\r\n"

        var packet = Data(header.utf8)
        packet.append(body)

        connection.send(content: packet, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private static func sanitizedDownloadName(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        let cleaned = raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        var name = String(cleaned)
        if !name.lowercased().hasSuffix(".jpg") && !name.lowercased().hasSuffix(".jpeg") {
            name += ".jpg"
        }
        return name
    }

    // MARK: - Zero-Dependency Pure Swift ZIP Store Builder (Method 0 + IEEE CRC-32)

    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFFFFFF
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            for i in 0..<data.count {
                let idx = Int((crc ^ UInt32(ptr[i])) & 0xFF)
                crc = crc32Table[idx] ^ (crc >> 8)
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    private static func appendLE16(_ out: inout Data, _ v: UInt16) {
        var le = v.littleEndian
        out.append(Data(bytes: &le, count: 2))
    }

    private static func appendLE32(_ out: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        out.append(Data(bytes: &le, count: 4))
    }

    private static func buildUncompressedZIP(entries: [(name: String, data: Data)]) -> Data {
        var archive = Data()
        var centralDir = Data()

        for entry in entries {
            let nameData = Data(entry.name.utf8)
            let checksum = crc32(entry.data)
            let size = UInt32(entry.data.count)
            let localOffset = UInt32(archive.count)

            // Local file header
            appendLE32(&archive, 0x04034B50)
            appendLE16(&archive, 20) // version needed
            appendLE16(&archive, 0x0800) // UTF-8 flag
            appendLE16(&archive, 0) // store (no compression)
            appendLE16(&archive, 0) // mod time
            appendLE16(&archive, 0) // mod date
            appendLE32(&archive, checksum)
            appendLE32(&archive, size)
            appendLE32(&archive, size)
            appendLE16(&archive, UInt16(nameData.count))
            appendLE16(&archive, 0) // extra len
            archive.append(nameData)
            archive.append(entry.data)

            // Central directory header
            appendLE32(&centralDir, 0x02014B50)
            appendLE16(&centralDir, 20)
            appendLE16(&centralDir, 20)
            appendLE16(&centralDir, 0x0800)
            appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0)
            appendLE32(&centralDir, checksum)
            appendLE32(&centralDir, size)
            appendLE32(&centralDir, size)
            appendLE16(&centralDir, UInt16(nameData.count))
            appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0)
            appendLE16(&centralDir, 0)
            appendLE32(&centralDir, 0)
            appendLE32(&centralDir, localOffset)
            centralDir.append(nameData)
        }

        let cdOffset = UInt32(archive.count)
        let cdSize = UInt32(centralDir.count)
        archive.append(centralDir)

        // End of central directory record
        appendLE32(&archive, 0x06054B50)
        appendLE16(&archive, 0)
        appendLE16(&archive, 0)
        appendLE16(&archive, UInt16(entries.count))
        appendLE16(&archive, UInt16(entries.count))
        appendLE32(&archive, cdSize)
        appendLE32(&archive, cdOffset)
        appendLE16(&archive, 0)

        return archive
    }

    // MARK: - Responsive Mobile Client Web Gallery (Vietnamese)

    private static let clientGalleryHTML = """
    <!DOCTYPE html>
    <html lang="vi">
    <head>
      <meta charset="utf-8">
      <meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=5, viewport-fit=cover">
      <title>Lúa Tether — Chọn & Tải Ảnh</title>
      <style>
        * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
        body {
          margin: 0; padding: 0; background: #0a0a0a; color: #f5f5f5;
          font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
          padding-bottom: 84px;
        }
        header {
          position: sticky; top: 0; z-index: 20;
          background: rgba(16,16,16,0.95); backdrop-filter: blur(12px);
          border-bottom: 1px solid #222; padding: 12px 14px;
          display: flex; align-items: center; justify-content: space-between; gap: 8px;
        }
        .brand { font-weight: 700; font-size: 16px; color: #fff; }
        .sub { font-size: 12px; color: #999; margin-top: 2px; }
        .btn {
          border: none; border-radius: 999px; padding: 8px 13px;
          font-size: 13px; font-weight: 600; cursor: pointer;
          background: #242424; color: #fff;
        }
        .btn-accent { background: #ff9500; color: #000; }
        .btn:disabled { opacity: 0.4; }
        .toolbar {
          display: flex; align-items: center; justify-content: space-between;
          padding: 10px 12px; background: #111; border-bottom: 1px solid #1e1e1e;
          gap: 8px;
        }
        .grid {
          display: grid; grid-template-columns: repeat(3, 1fr); gap: 4px;
          padding: 6px;
        }
        .card {
          position: relative; aspect-ratio: 3 / 4; overflow: hidden;
          border-radius: 6px; background: #1a1a1a; border: 2px solid transparent;
        }
        .card.selected { border-color: #ff9500; }
        .card img {
          width: 100%; height: 100%; object-fit: cover; display: block;
        }
        .badge {
          position: absolute; left: 5px; bottom: 5px;
          font-size: 10px; font-weight: 700; background: rgba(0,0,0,0.65);
          padding: 2px 6px; border-radius: 4px; color: #fff;
        }
        .check {
          position: absolute; top: 6px; right: 6px; width: 26px; height: 26px;
          border-radius: 50%; border: 2px solid #fff; background: rgba(0,0,0,0.45);
          display: flex; align-items: center; justify-content: center;
          font-size: 14px; font-weight: 800; color: transparent; cursor: pointer;
        }
        .card.selected .check {
          background: #ff9500; border-color: #ff9500; color: #000;
        }
        .bottom-bar {
          position: fixed; left: 0; right: 0; bottom: 0; z-index: 25;
          background: rgba(18,18,18,0.96); backdrop-filter: blur(12px);
          border-top: 1px solid #262626; padding: 12px 14px calc(12px + env(safe-area-inset-bottom));
          display: flex; align-items: center; justify-content: space-between; gap: 10px;
        }
        .lightbox {
          position: fixed; inset: 0; z-index: 50; background: #000;
          display: none; flex-direction: column;
        }
        .lightbox.open { display: flex; }
        .lb-top {
          display: flex; align-items: center; justify-content: space-between;
          padding: 12px 14px; background: rgba(0,0,0,0.75);
        }
        .lb-body {
          flex: 1; display: flex; align-items: center; justify-content: center;
          overflow: hidden; position: relative;
        }
        .lb-body img {
          max-width: 100%; max-height: 100%; object-fit: contain;
        }
        .lb-foot {
          padding: 12px 14px calc(14px + env(safe-area-inset-bottom));
          background: rgba(16,16,16,0.94); border-top: 1px solid #222;
        }
        .lb-meta { font-size: 12px; color: #ff9500; margin-bottom: 10px; text-align: center; }
        .lb-actions { display: flex; gap: 10px; justify-content: center; }
        .empty { text-align: center; color: #888; padding: 60px 20px; font-size: 14px; }
      </style>
    </head>
    <body>
      <header>
        <div>
          <div class="brand">Lúa Tether · Chọn ảnh</div>
          <div class="sub" id="countText">Đang tải danh sách ảnh...</div>
        </div>
        <button class="btn" onclick="loadPhotos()">Làm mới</button>
      </header>

      <div class="toolbar">
        <button class="btn" id="selectAllBtn" onclick="toggleSelectAll()">Chọn tất cả</button>
        <span style="font-size:12px;color:#999;" id="selText">Đã chọn 0</span>
      </div>

      <div class="grid" id="grid"></div>
      <div class="empty" id="emptyState" style="display:none;">Chưa có ảnh nào được chia sẻ.</div>

      <div class="bottom-bar">
        <div style="font-size:13px;color:#ccc;" id="barStatus">Chạm vòng tròn để chọn ảnh</div>
        <button class="btn btn-accent" id="dlBtn" disabled onclick="downloadSelected()">Tải ảnh</button>
      </div>

      <div class="lightbox" id="lightbox">
        <div class="lb-top">
          <button class="btn" onclick="closeLightbox()">Đóng</button>
          <span id="lbTitle" style="font-size:13px;font-weight:600;"></span>
          <button class="btn" id="lbSelectBtn" onclick="toggleCurrentInLightbox()">Chọn</button>
        </div>
        <div class="lb-body">
          <img id="lbImg" src="" alt="Preview">
        </div>
        <div class="lb-foot">
          <div class="lb-meta" id="lbMeta"></div>
          <div class="lb-actions">
            <button class="btn" onclick="stepLightbox(-1)">◀ Trước</button>
            <a class="btn btn-accent" id="lbDownloadLink" download style="text-decoration:none;">Tải ảnh gốc</a>
            <button class="btn" onclick="stepLightbox(1)">Sau ▶</button>
          </div>
        </div>
      </div>

      <script>
        let photos = [];
        let selected = new Set();
        let currentIndex = 0;

        async function loadPhotos() {
          try {
            const res = await fetch('/api/photos', { cache: 'no-store' });
            const data = await res.json();
            photos = (data.photos || []).slice().reverse();
            renderGrid();
          } catch (e) {
            document.getElementById('countText').textContent = 'Mất kết nối máy chủ iPhone';
          }
        }

        function renderGrid() {
          const grid = document.getElementById('grid');
          const empty = document.getElementById('emptyState');
          document.getElementById('countText').textContent = photos.length + ' ảnh chất lượng gốc';
          if (photos.length === 0) {
            grid.innerHTML = '';
            empty.style.display = 'block';
            updateSelectionUI();
            return;
          }
          empty.style.display = 'none';
          grid.innerHTML = photos.map((p, idx) => {
            const isSel = selected.has(p.id);
            return `
              <div class="card ${isSel ? 'selected' : ''}" id="card-${p.id}">
                <img src="${p.thumbUrl}" loading="lazy" onclick="openLightbox(${idx})">
                <div class="badge">#${p.index}</div>
                <div class="check" onclick="event.stopPropagation(); toggleSelect('${p.id}')">✓</div>
              </div>
            `;
          }).join('');
          updateSelectionUI();
        }

        function toggleSelect(id) {
          if (selected.has(id)) selected.delete(id);
          else selected.add(id);
          const card = document.getElementById('card-' + id);
          if (card) card.classList.toggle('selected', selected.has(id));
          updateSelectionUI();
        }

        function toggleSelectAll() {
          if (selected.size === photos.length && photos.length > 0) {
            selected.clear();
          } else {
            photos.forEach(p => selected.add(p.id));
          }
          renderGrid();
        }

        function updateSelectionUI() {
          const n = selected.size;
          const allSel = photos.length > 0 && n === photos.length;
          document.getElementById('selectAllBtn').textContent = allSel ? 'Bỏ chọn hết' : 'Chọn tất cả';
          document.getElementById('selText').textContent = 'Đã chọn ' + n;
          document.getElementById('barStatus').textContent = n > 0 ? ('Đã chọn ' + n + ' ảnh gốc') : 'Chạm ảnh để xem to, tích vòng tròn để chọn';
          const btn = document.getElementById('dlBtn');
          btn.disabled = n === 0;
          btn.textContent = n === 1 ? 'Tải 1 ảnh gốc' : (n > 1 ? ('Tải ' + n + ' ảnh (.zip)') : 'Tải ảnh');
        }

        function downloadSelected() {
          const ids = Array.from(selected);
          if (ids.length === 0) return;
          if (ids.length === 1) {
            window.location.href = '/download/' + encodeURIComponent(ids[0]);
          } else {
            window.location.href = '/download-zip?ids=' + encodeURIComponent(ids.join(','));
          }
        }

        function openLightbox(idx) {
          currentIndex = idx;
          updateLightbox();
          document.getElementById('lightbox').classList.add('open');
        }

        function closeLightbox() {
          document.getElementById('lightbox').classList.remove('open');
        }

        function stepLightbox(delta) {
          if (photos.length === 0) return;
          currentIndex = (currentIndex + delta + photos.length) % photos.length;
          updateLightbox();
        }

        function updateLightbox() {
          const p = photos[currentIndex];
          if (!p) return;
          document.getElementById('lbTitle').textContent = '#' + p.index + ' · ' + p.name;
          document.getElementById('lbImg').src = p.fullUrl;
          document.getElementById('lbMeta').textContent = p.summary + '  ·  ' + p.size;
          const dl = document.getElementById('lbDownloadLink');
          dl.href = p.downloadUrl;
          dl.setAttribute('download', p.name);
          const selBtn = document.getElementById('lbSelectBtn');
          const isSel = selected.has(p.id);
          selBtn.textContent = isSel ? '✓ Đã chọn' : 'Chọn';
          selBtn.className = isSel ? 'btn btn-accent' : 'btn';
        }

        function toggleCurrentInLightbox() {
          const p = photos[currentIndex];
          if (!p) return;
          toggleSelect(p.id);
          updateLightbox();
        }

        loadPhotos();
        setInterval(loadPhotos, 6000);
      </script>
    </body>
    </html>
    """
}
