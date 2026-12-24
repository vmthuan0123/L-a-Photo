import Photos
import PhotosUI
import SwiftUI
import UIKit

struct ContentView: View {
    @StateObject private var tether = CameraTetherManager()
    @StateObject private var qrServer = LocalPhotoServer()

    @State private var photos: [CapturedPhoto] = []
    @State private var selectedIDs: Set<UUID> = []
    @State private var newestFirst: Bool = true

    // Full-screen viewer state
    @State private var viewingPhotoID: UUID? = nil

    // Sheets & pickers
    @State private var showCameraSheet: Bool = false
    @State private var showQRSheet: Bool = false
    @State private var showPhotoPicker: Bool = false
    @State private var pickerItems: [PhotosPickerItem] = []

    // Export state
    @State private var isExporting: Bool = false
    @State private var exportProgressText: String = ""
    @State private var toastMessage: String? = nil
    @State private var shareItems: [Any] = []
    @State private var showShareSheet: Bool = false

    private var displayedPhotos: [CapturedPhoto] {
        newestFirst ? photos.reversed() : photos
    }

    private var allSelected: Bool {
        !photos.isEmpty && selectedIDs.count == photos.count
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    cameraStatusBanner
                    selectionToolbar
                    if photos.isEmpty {
                        emptyStateView
                    } else {
                        ninePhotoGridView
                    }
                }

                if isExporting {
                    exportOverlay
                }

                if let msg = toastMessage {
                    VStack {
                        Spacer()
                        Text(msg)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color(white: 0.16).opacity(0.95), in: Capsule())
                            .overlay(Capsule().stroke(Color.orange.opacity(0.6), lineWidth: 1))
                            .padding(.bottom, 28)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showPhotoPicker = true
                    } label: {
                        Image(systemName: "photo.badge.plus")
                            .font(.title3)
                            .foregroundStyle(Color.white)
                    }
                }
                ToolbarItem(placement: .principal) {
                    Text("Lúa Tether")
                        .font(.headline.bold())
                        .foregroundStyle(Color.white)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        Button {
                            syncQRServerPhotos()
                            if !qrServer.isRunning {
                                qrServer.start(photos: currentQRPhotos())
                            } else {
                                qrServer.refreshNetworkInterfaces()
                            }
                            showQRSheet = true
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "qrcode")
                                    .font(.headline)
                                if qrServer.isRunning {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .foregroundStyle(qrServer.isRunning ? Color.green : Color.white)
                        }

                        Button {
                            showCameraSheet = true
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: tether.isConnected ? "camera.fill" : "camera")
                                if tether.isConnected {
                                    Circle()
                                        .fill(Color.green)
                                        .frame(width: 7, height: 7)
                                }
                            }
                            .foregroundStyle(tether.isConnected ? Color.green : Color.orange)
                        }
                    }
                }
            }
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $pickerItems,
            maxSelectionCount: 50,
            matching: .images
        )
        .onChange(of: pickerItems) { _, newItems in
            guard !newItems.isEmpty else { return }
            loadPickedPhotos(newItems)
            pickerItems = []
        }
        .sheet(isPresented: $showCameraSheet) {
            cameraControlSheet
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showQRSheet) {
            qrShareSheet
                .presentationDetents([.large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: photos) { _, _ in
            syncQRServerPhotos()
        }
        .onChange(of: selectedIDs) { _, _ in
            syncQRServerPhotos()
        }
        .sheet(isPresented: $showShareSheet) {
            ShareActivityView(items: shareItems)
        }
        .fullScreenCover(isPresented: Binding(
            get: { viewingPhotoID != nil },
            set: { if !$0 { viewingPhotoID = nil } }
        )) {
            if let currentID = viewingPhotoID {
                PhotoFullScreenViewer(
                    photos: displayedPhotos,
                    initialPhotoID: currentID,
                    selectedIDs: $selectedIDs,
                    onExportSingle: { photo in
                        exportPhotosToLibrary([photo])
                    },
                    onShareSingle: { photo in
                        prepareShare([photo])
                    },
                    onDeleteSingle: { photo in
                        deletePhoto(photo)
                    },
                    onDismiss: {
                        viewingPhotoID = nil
                    }
                )
            }
        }
        .onAppear {
            setupTetherCallbacks()
            tether.startScanning()
        }
    }

    // MARK: - Camera Status Banner

    private var cameraStatusBanner: some View {
        Button {
            showCameraSheet = true
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(tether.isConnected ? Color.green : (tether.isScanning ? Color.orange : Color.gray))
                    .frame(width: 9, height: 9)

                VStack(alignment: .leading, spacing: 1) {
                    Text(tether.isConnected ? (tether.connectedCameraName ?? "Fujifilm USB") : "Máy ảnh USB")
                        .font(.caption.bold())
                        .foregroundStyle(Color.white)
                    Text(tether.statusText)
                        .font(.caption2)
                        .foregroundStyle(Color.gray)
                        .lineLimit(1)
                }

                Spacer()

                if tether.isConnected {
                    Button {
                        tether.importLatestPhotoFromCamera()
                    } label: {
                        Label("Kéo ảnh", systemImage: "arrow.down.circle.fill")
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(Color.orange, in: Capsule())
                            .foregroundStyle(Color.black)
                    }
                    .buttonStyle(.plain)
                } else {
                    Text("Kết nối")
                        .font(.caption.bold())
                        .foregroundStyle(Color.orange)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Color(white: 0.10))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Selection, Select All & Export Toolbar

    private var selectionToolbar: some View {
        HStack(spacing: 8) {
            Button {
                toggleSelectAll()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: allSelected ? "checkmark.circle.fill" : "circle")
                        .font(.subheadline)
                    Text(allSelected ? "Bỏ chọn hết" : "Chọn tất cả")
                        .font(.caption.bold())
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(allSelected ? Color.orange.opacity(0.22) : Color(white: 0.15), in: Capsule())
                .foregroundStyle(allSelected ? Color.orange : Color.white)
            }
            .disabled(photos.isEmpty)
            .opacity(photos.isEmpty ? 0.45 : 1.0)

            Button {
                newestFirst.toggle()
            } label: {
                Image(systemName: newestFirst ? "arrow.down.circle" : "arrow.up.circle")
                    .font(.subheadline)
                    .padding(7)
                    .background(Color(white: 0.15), in: Circle())
                    .foregroundStyle(Color.white)
            }
            .disabled(photos.isEmpty)

            Spacer()

            Text("\(photos.count) ảnh")
                .font(.caption)
                .foregroundStyle(Color.gray)

            Menu {
                Button {
                    let targets = photos.filter { selectedIDs.contains($0.id) }
                    exportPhotosToLibrary(targets)
                } label: {
                    Label("Lưu vào Thư viện ảnh (\(selectedIDs.count))", systemImage: "photo.on.rectangle.angled")
                }

                Button {
                    let targets = photos.filter { selectedIDs.contains($0.id) }
                    prepareShare(targets)
                } label: {
                    Label("Chia sẻ / Lưu vào Tệp (\(selectedIDs.count))", systemImage: "square.and.arrow.up")
                }

                if !selectedIDs.isEmpty {
                    Divider()
                    Button(role: .destructive) {
                        removeSelectedPhotos()
                    } label: {
                        Label("Xoá ảnh đã chọn khỏi danh sách", systemImage: "trash")
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "square.and.arrow.up")
                        .font(.caption.bold())
                    Text(selectedIDs.isEmpty ? "Xuất ảnh" : "Xuất (\(selectedIDs.count))")
                        .font(.caption.bold())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(selectedIDs.isEmpty ? Color(white: 0.18) : Color.orange, in: Capsule())
                .foregroundStyle(selectedIDs.isEmpty ? Color.gray : Color.black)
            }
            .disabled(selectedIDs.isEmpty)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color(white: 0.06))
    }

    // MARK: - 9-Photo 3x3 Grid

    private var ninePhotoGridView: some View {
        GeometryReader { geo in
            let spacing: CGFloat = 4
            let sidePadding: CGFloat = 6
            let cellWidth = max(60, (geo.size.width - sidePadding * 2 - spacing * 2) / 3.0)
            // Height sized so 3 rows x 3 columns = exactly 9 photos fill the viewport cleanly
            let idealCellHeight = max(cellWidth * 1.12, (geo.size.height - spacing * 4 - 12) / 3.0)
            let cellHeight = min(idealCellHeight, cellWidth * 1.48)

            let columns = [
                GridItem(.fixed(cellWidth), spacing: spacing),
                GridItem(.fixed(cellWidth), spacing: spacing),
                GridItem(.fixed(cellWidth), spacing: spacing)
            ]

            ScrollView {
                LazyVGrid(columns: columns, spacing: spacing) {
                    ForEach(Array(displayedPhotos.enumerated()), id: \.element.id) { idx, photo in
                        let isSelected = selectedIDs.contains(photo.id)
                        photoGridCell(
                            photo: photo,
                            indexNumber: newestFirst ? (photos.count - idx) : (idx + 1),
                            isSelected: isSelected,
                            width: cellWidth,
                            height: cellHeight
                        )
                    }
                }
                .padding(.horizontal, sidePadding)
                .padding(.vertical, 6)
            }
        }
    }

    private func photoGridCell(
        photo: CapturedPhoto,
        indexNumber: Int,
        isSelected: Bool,
        width: CGFloat,
        height: CGFloat
    ) -> some View {
        ZStack(alignment: .topTrailing) {
            Image(uiImage: photo.thumbnail)
                .resizable()
                .scaledToFill()
                .frame(width: width, height: height)
                .clipped()
                .contentShape(Rectangle())
                .onTapGesture {
                    viewingPhotoID = photo.id
                }

            // Bottom gradient with index + quick ISO/format badge
            VStack {
                Spacer()
                HStack(spacing: 4) {
                    Text("#\(indexNumber)")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.white)
                    Spacer()
                    if photo.metadata.isoText != "—" {
                        Text(photo.metadata.isoText)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.9))
                    } else {
                        Text(photo.metadata.formatLabel.components(separatedBy: " ").first ?? "JPG")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Color.white.opacity(0.85))
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    LinearGradient(
                        colors: [Color.clear, Color.black.opacity(0.72)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
            }
            .allowsHitTesting(false)

            // Top-right selection checkbox (large tap target for quick culling!)
            Button {
                toggleSelection(photo.id)
            } label: {
                ZStack {
                    Circle()
                        .fill(isSelected ? Color.orange : Color.black.opacity(0.45))
                        .frame(width: 26, height: 26)
                    Circle()
                        .stroke(Color.white, lineWidth: 1.6)
                        .frame(width: 26, height: 26)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 12, weight: .bold))
                            .foregroundStyle(Color.black)
                    }
                }
                .padding(7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isSelected ? Color.orange : Color.white.opacity(0.12), lineWidth: isSelected ? 2.5 : 0.8)
        )
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 56))
                .foregroundStyle(Color.orange)

            VStack(spacing: 6) {
                Text("Chưa có ảnh nào")
                    .font(.title3.bold())
                    .foregroundStyle(Color.white)
                Text("Cắm cáp USB nối máy ảnh Fujifilm để nhận ảnh tự động vào khung 9 ảnh, hoặc thêm ảnh từ Thư viện.")
                    .font(.subheadline)
                    .foregroundStyle(Color.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }

            HStack(spacing: 12) {
                Button {
                    showCameraSheet = true
                } label: {
                    Label("Máy ảnh USB", systemImage: "cable.connector")
                        .font(.subheadline.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(Color.orange, in: Capsule())
                        .foregroundStyle(Color.black)
                }

                Button {
                    showPhotoPicker = true
                } label: {
                    Label("Mở thư viện", systemImage: "photo.on.rectangle")
                        .font(.subheadline.bold())
                        .padding(.horizontal, 16)
                        .padding(.vertical, 11)
                        .background(Color(white: 0.18), in: Capsule())
                        .foregroundStyle(Color.white)
                }
            }
            Spacer()
        }
    }

    // MARK: - Camera Tether Control Sheet

    private var cameraControlSheet: some View {
        NavigationStack {
            List {
                Section("Kết nối máy ảnh USB (Fujifilm X-T2)") {
                    HStack {
                        Text("Trạng thái")
                        Spacer()
                        Text(tether.isConnected ? "Đã kết nối" : (tether.isScanning ? "Đang quét..." : "Chưa kết nối"))
                            .foregroundStyle(tether.isConnected ? Color.green : Color.orange)
                            .bold()
                    }
                    if let name = tether.connectedCameraName {
                        HStack {
                            Text("Thiết bị")
                            Spacer()
                            Text(name).foregroundStyle(Color.secondary)
                        }
                    }
                    HStack {
                        Text("Đã nhận trong phiên")
                        Spacer()
                        Text("\(tether.receivedCount) ảnh").foregroundStyle(Color.secondary)
                    }
                    if let last = tether.lastFileName {
                        HStack {
                            Text("Ảnh mới nhất")
                            Spacer()
                            Text(last).foregroundStyle(Color.secondary)
                        }
                    }
                }

                Section("Thao tác") {
                    Button {
                        tether.startScanning()
                    } label: {
                        Label("Quét lại cổng USB", systemImage: "arrow.clockwise")
                    }

                    Button {
                        tether.importLatestPhotoFromCamera()
                    } label: {
                        Label("Kéo ảnh mới nhất từ máy ảnh", systemImage: "arrow.down.circle")
                    }
                    .disabled(!tether.isConnected)

                    if tether.isConnected || tether.isScanning {
                        Button(role: .destructive) {
                            tether.stopScanning()
                        } label: {
                            Label("Ngắt kết nối USB", systemImage: "xmark.circle")
                        }
                    }
                }

                Section("Nhật ký kết nối") {
                    Text(tether.statusText)
                        .font(.caption)
                        .foregroundStyle(Color.primary)
                    Text(tether.debugLog)
                        .font(.caption2.monospaced())
                        .foregroundStyle(Color.secondary)
                }
            }
            .navigationTitle("Máy ảnh USB")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") { showCameraSheet = false }
                }
            }
        }
    }

    // MARK: - QR Client Share Sheet

    private func currentQRPhotos() -> [CapturedPhoto] {
        if qrServer.shareOnlySelected && !selectedIDs.isEmpty {
            return photos.filter { selectedIDs.contains($0.id) }
        }
        return photos
    }

    private func syncQRServerPhotos() {
        qrServer.updatePhotos(currentQRPhotos())
    }

    private var qrShareSheet: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let urlStr = qrServer.shareURLString,
                       let qrImg = LocalPhotoServer.generateQRCodeImage(from: urlStr) {
                        VStack(spacing: 12) {
                            Image(uiImage: qrImg)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 230, height: 230)
                                .padding(14)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 16))

                            Text(urlStr)
                                .font(.callout.monospaced().bold())
                                .foregroundStyle(Color.orange)
                                .textSelection(.enabled)

                            Text("Khách quét mã QR bằng Camera điện thoại để xem lưới ảnh, phóng to, chọn ảnh và tải trực tiếp về máy.")
                                .font(.caption)
                                .foregroundStyle(Color.gray)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12)
                        }
                        .padding(.top, 8)
                    } else {
                        VStack(spacing: 10) {
                            Image(systemName: "wifi.exclamationmark")
                                .font(.system(size: 44))
                                .foregroundStyle(Color.orange)
                            Text("Chưa thấy mạng Wi-Fi hoặc Điểm phát sóng")
                                .font(.subheadline.bold())
                                .foregroundStyle(Color.white)
                            Text("Hãy nối iPhone với Wi-Fi chung hoặc bật Điểm truy cập cá nhân (Personal Hotspot) để khách kết nối vào iPhone của bạn, sau đó bấm Làm mới mạng.")
                                .font(.caption)
                                .foregroundStyle(Color.gray)
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 18)
                        }
                        .padding(.vertical, 28)
                    }

                    VStack(spacing: 10) {
                        HStack {
                            Text("Phạm vi ảnh chia sẻ")
                                .font(.subheadline)
                                .foregroundStyle(Color.white)
                            Spacer()
                            Picker("", selection: Binding(
                                get: { qrServer.shareOnlySelected },
                                set: { newVal in
                                    qrServer.shareOnlySelected = newVal
                                    syncQRServerPhotos()
                                }
                            )) {
                                Text("Tất cả (\(photos.count))").tag(false)
                                Text("Đã chọn (\(selectedIDs.count))").tag(true)
                            }
                            .pickerStyle(.segmented)
                            .frame(width: 210)
                        }

                        if qrServer.availableEndpoints.count > 1 {
                            HStack {
                                Text("Mạng đang phát")
                                    .font(.subheadline)
                                    .foregroundStyle(Color.white)
                                Spacer()
                                Picker("Mạng", selection: $qrServer.selectedEndpointID) {
                                    ForEach(qrServer.availableEndpoints) { ep in
                                        Text(ep.label).tag(ep.id)
                                    }
                                }
                                .pickerStyle(.menu)
                                .tint(Color.orange)
                            }
                        }

                        HStack {
                            Text("Trạng thái")
                                .font(.caption)
                                .foregroundStyle(Color.gray)
                            Spacer()
                            Text(qrServer.statusText)
                                .font(.caption.bold())
                                .foregroundStyle(qrServer.isRunning ? Color.green : Color.orange)
                        }

                        HStack {
                            Text("Lượt khách mở trang")
                                .font(.caption)
                                .foregroundStyle(Color.gray)
                            Spacer()
                            Text("\(qrServer.clientVisitCount)")
                                .font(.caption.bold())
                                .foregroundStyle(Color.white)
                        }
                    }
                    .padding(14)
                    .background(Color(white: 0.12), in: RoundedRectangle(cornerRadius: 14))

                    HStack(spacing: 12) {
                        Button {
                            qrServer.refreshNetworkInterfaces()
                            syncQRServerPhotos()
                        } label: {
                            Label("Làm mới mạng", systemImage: "arrow.clockwise")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color(white: 0.20), in: RoundedRectangle(cornerRadius: 12))
                                .foregroundStyle(Color.white)
                        }

                        Button {
                            if qrServer.isRunning {
                                qrServer.stop()
                            } else {
                                qrServer.start(photos: currentQRPhotos())
                            }
                        } label: {
                            Label(qrServer.isRunning ? "Tắt chia sẻ QR" : "Bật chia sẻ QR", systemImage: qrServer.isRunning ? "stop.circle.fill" : "play.circle.fill")
                                .font(.subheadline.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(qrServer.isRunning ? Color.red.opacity(0.85) : Color.orange, in: RoundedRectangle(cornerRadius: 12))
                                .foregroundStyle(qrServer.isRunning ? Color.white : Color.black)
                        }
                    }

                    Text("Mẹo chụp ngoài trời không có Wi-Fi: Bật Điểm truy cập cá nhân (Personal Hotspot) trên iPhone này để khách bắt sóng rồi quét mã QR — tải ảnh gốc cực nhanh, không tốn 4G.")
                        .font(.caption2)
                        .foregroundStyle(Color.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 8)
                }
                .padding(16)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationTitle("Mã QR cho khách tải ảnh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Xong") { showQRSheet = false }
                }
            }
        }
    }

    // MARK: - Export Progress Overlay

    private var exportOverlay: some View {
        ZStack {
            Color.black.opacity(0.65).ignoresSafeArea()
            VStack(spacing: 14) {
                ProgressView()
                    .tint(Color.orange)
                    .scaleEffect(1.2)
                Text(exportProgressText)
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.white)
            }
            .padding(24)
            .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    // MARK: - Actions & Helpers

    private func setupTetherCallbacks() {
        tether.autoSaveToPhotos = false
        tether.onNewPhotoDataCaptured = { image, fileName, data in
            DispatchQueue.global(qos: .userInitiated).async {
                let item = CapturedPhoto.make(image: image, rawData: data, fileName: fileName)
                DispatchQueue.main.async {
                    photos.append(item)
                    showToast("Đã nhận \(fileName)")
                }
            }
        }
    }

    private func loadPickedPhotos(_ items: [PhotosPickerItem]) {
        Task {
            var added: [CapturedPhoto] = []
            for (i, item) in items.enumerated() {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    let name = "PHOTO_\(photos.count + i + 1).JPG"
                    let captured = CapturedPhoto.make(image: img, rawData: data, fileName: name)
                    added.append(captured)
                }
            }
            await MainActor.run {
                if !added.isEmpty {
                    photos.append(contentsOf: added)
                    showToast("Đã thêm \(added.count) ảnh")
                }
            }
        }
    }

    private func toggleSelection(_ id: UUID) {
        if selectedIDs.contains(id) {
            selectedIDs.remove(id)
        } else {
            selectedIDs.insert(id)
        }
    }

    private func toggleSelectAll() {
        if allSelected {
            selectedIDs.removeAll()
        } else {
            selectedIDs = Set(photos.map { $0.id })
        }
    }

    private func deletePhoto(_ photo: CapturedPhoto) {
        photos.removeAll { $0.id == photo.id }
        selectedIDs.remove(photo.id)
    }

    private func removeSelectedPhotos() {
        let count = selectedIDs.count
        photos.removeAll { selectedIDs.contains($0.id) }
        selectedIDs.removeAll()
        showToast("Đã xoá \(count) ảnh khỏi danh sách")
    }

    private func exportPhotosToLibrary(_ targets: [CapturedPhoto]) {
        guard !targets.isEmpty else { return }
        isExporting = true
        exportProgressText = "Đang xin quyền Thư viện ảnh..."

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    isExporting = false
                    showToast("Chưa cấp quyền lưu ảnh vào Photos")
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var successCount = 0
                let total = targets.count

                for (idx, photo) in targets.enumerated() {
                    DispatchQueue.main.async {
                        exportProgressText = "Đang xuất ảnh \(idx + 1)/\(total)..."
                    }

                    let sem = DispatchSemaphore(value: 0)
                    PHPhotoLibrary.shared().performChanges({
                        if let rawData = photo.rawData {
                            let req = PHAssetCreationRequest.forAsset()
                            req.addResource(with: .photo, data: rawData, options: nil)
                        } else {
                            PHAssetChangeRequest.creationRequestForAsset(from: photo.image)
                        }
                    }) { ok, _ in
                        if ok { successCount += 1 }
                        sem.signal()
                    }
                    sem.wait()
                }

                DispatchQueue.main.async {
                    isExporting = false
                    showToast("Đã xuất \(successCount)/\(total) ảnh vào Photos")
                }
            }
        }
    }

    private func prepareShare(_ targets: [CapturedPhoto]) {
        guard !targets.isEmpty else { return }
        let items: [Any] = targets.map { photo in
            if let data = photo.rawData {
                return data
            }
            return photo.image
        }
        shareItems = items
        showShareSheet = true
    }

    private func showToast(_ text: String) {
        withAnimation(.easeInOut(duration: 0.2)) {
            toastMessage = text
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
            withAnimation(.easeInOut(duration: 0.2)) {
                if toastMessage == text {
                    toastMessage = nil
                }
            }
        }
    }
}

// MARK: - Full-Screen Zoom Viewer & Complete EXIF Inspector

struct PhotoFullScreenViewer: View {
    let photos: [CapturedPhoto]
    let initialPhotoID: UUID
    @Binding var selectedIDs: Set<UUID>
    let onExportSingle: (CapturedPhoto) -> Void
    let onShareSingle: (CapturedPhoto) -> Void
    let onDeleteSingle: (CapturedPhoto) -> Void
    let onDismiss: () -> Void

    @State private var currentID: UUID
    @State private var showDetailsSheet: Bool = false

    init(
        photos: [CapturedPhoto],
        initialPhotoID: UUID,
        selectedIDs: Binding<Set<UUID>>,
        onExportSingle: @escaping (CapturedPhoto) -> Void,
        onShareSingle: @escaping (CapturedPhoto) -> Void,
        onDeleteSingle: @escaping (CapturedPhoto) -> Void,
        onDismiss: @escaping () -> Void
    ) {
        self.photos = photos
        self.initialPhotoID = initialPhotoID
        self._selectedIDs = selectedIDs
        self.onExportSingle = onExportSingle
        self.onShareSingle = onShareSingle
        self.onDeleteSingle = onDeleteSingle
        self.onDismiss = onDismiss
        self._currentID = State(initialValue: initialPhotoID)
    }

    private var currentPhoto: CapturedPhoto? {
        photos.first { $0.id == currentID } ?? photos.first
    }

    private var currentIndex: Int {
        photos.firstIndex { $0.id == currentID } ?? 0
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if photos.isEmpty {
                VStack(spacing: 12) {
                    Text("Không còn ảnh nào")
                        .foregroundStyle(Color.gray)
                    Button("Đóng") { onDismiss() }
                        .foregroundStyle(Color.orange)
                }
            } else {
                TabView(selection: $currentID) {
                    ForEach(photos) { photo in
                        ZoomablePhotoView(image: photo.image)
                            .tag(photo.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                .ignoresSafeArea()

                VStack {
                    topBar
                    Spacer()
                    if let photo = currentPhoto {
                        bottomInfoBar(for: photo)
                    }
                }
            }
        }
        .sheet(isPresented: $showDetailsSheet) {
            if let photo = currentPhoto {
                PhotoEXIFDetailSheet(metadata: photo.metadata)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline.bold())
                    .foregroundStyle(Color.white)
                    .padding(10)
                    .background(Color.black.opacity(0.55), in: Circle())
            }

            Spacer()

            Text("\(currentIndex + 1) / \(photos.count)")
                .font(.subheadline.bold())
                .foregroundStyle(Color.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.55), in: Capsule())

            Spacer()

            if let photo = currentPhoto {
                let isSelected = selectedIDs.contains(photo.id)
                Button {
                    if isSelected {
                        selectedIDs.remove(photo.id)
                    } else {
                        selectedIDs.insert(photo.id)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        Text(isSelected ? "Đã chọn" : "Chọn")
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(isSelected ? Color.orange : Color.black.opacity(0.55), in: Capsule())
                    .foregroundStyle(isSelected ? Color.black : Color.white)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
    }

    private func bottomInfoBar(for photo: CapturedPhoto) -> some View {
        VStack(spacing: 10) {
            // Quick EXIF Strip
            VStack(spacing: 3) {
                Text(photo.metadata.fileName)
                    .font(.caption.bold())
                    .foregroundStyle(Color.white)
                    .lineLimit(1)
                Text(photo.metadata.quickSummary)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Color.orange)
                    .lineLimit(1)
            }

            // Action Buttons
            HStack(spacing: 18) {
                Button {
                    showDetailsSheet = true
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "info.circle.fill")
                            .font(.title3)
                        Text("Chi tiết")
                            .font(.caption2)
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                }

                Button {
                    onExportSingle(photo)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.down.fill")
                            .font(.title3)
                        Text("Lưu Photos")
                            .font(.caption2)
                    }
                    .foregroundStyle(Color.orange)
                    .frame(maxWidth: .infinity)
                }

                Button {
                    onShareSingle(photo)
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.title3)
                        Text("Chia sẻ")
                            .font(.caption2)
                    }
                    .foregroundStyle(Color.white)
                    .frame(maxWidth: .infinity)
                }

                Button(role: .destructive) {
                    let remaining = photos.filter { $0.id != photo.id }
                    onDeleteSingle(photo)
                    if let next = remaining.first {
                        currentID = next.id
                    } else {
                        onDismiss()
                    }
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.title3)
                        Text("Xoá")
                            .font(.caption2)
                    }
                    .foregroundStyle(Color.red)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 22)
        .background(
            LinearGradient(
                colors: [Color.black.opacity(0.0), Color.black.opacity(0.86)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}

// MARK: - Pinch & Double-Tap Zoomable Image View

struct ZoomablePhotoView: View {
    let image: UIImage

    @State private var scale: CGFloat = 1.0
    @State private var lastScale: CGFloat = 1.0
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                .gesture(
                    MagnificationGesture()
                        .onChanged { value in
                            let next = lastScale * value
                            scale = max(1.0, min(6.0, next))
                        }
                        .onEnded { _ in
                            lastScale = scale
                            if scale <= 1.01 {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                    scale = 1.0
                                    lastScale = 1.0
                                    offset = .zero
                                    lastOffset = .zero
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: scale > 1.02 ? 2 : 9999)
                        .onChanged { value in
                            guard scale > 1.02 else { return }
                            let maxX = geo.size.width * (scale - 1.0) * 0.5
                            let maxY = geo.size.height * (scale - 1.0) * 0.5
                            let nx = max(-maxX, min(maxX, lastOffset.width + value.translation.width))
                            let ny = max(-maxY, min(maxY, lastOffset.height + value.translation.height))
                            offset = CGSize(width: nx, height: ny)
                        }
                        .onEnded { _ in
                            lastOffset = offset
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                        if scale > 1.2 {
                            scale = 1.0
                            lastScale = 1.0
                            offset = .zero
                            lastOffset = .zero
                        } else {
                            scale = 2.6
                            lastScale = 2.6
                        }
                    }
                }
        }
    }
}

// MARK: - Complete EXIF Detail Sheet

struct PhotoEXIFDetailSheet: View {
    let metadata: PhotoMetadata
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Thông số chụp (EXIF)") {
                    detailRow("Khẩu độ", metadata.apertureText)
                    detailRow("Tốc độ màn trập", metadata.shutterText)
                    detailRow("ISO", metadata.isoText)
                    detailRow("Tiêu cự", metadata.focalLengthText)
                    detailRow("Bù trừ sáng (EV)", metadata.exposureBiasText)
                    detailRow("Chế độ đo sáng", metadata.meteringModeText)
                    detailRow("Cân bằng trắng (WB)", metadata.whiteBalanceText)
                    detailRow("Đèn Flash", metadata.flashText)
                }

                Section("Thiết bị & Màu sắc") {
                    detailRow("Máy ảnh", metadata.cameraModel)
                    detailRow("Ống kính", metadata.lensModel)
                    detailRow("Không gian màu", metadata.colorSpaceText)
                }

                Section("Thông tin tệp ảnh") {
                    detailRow("Tên file", metadata.fileName)
                    detailRow("Định dạng", metadata.formatLabel)
                    detailRow("Độ phân giải", metadata.resolutionText)
                    detailRow("Tỉ lệ khung hình", metadata.aspectRatioText)
                    detailRow("Dung lượng", metadata.fileSizeText)
                    detailRow("Thời gian chụp", metadata.captureDateText)
                }
            }
            .navigationTitle("Chi tiết ảnh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(label)
                .foregroundStyle(Color.secondary)
            Spacer(minLength: 12)
            Text(value)
                .multilineTextAlignment(.trailing)
                .foregroundStyle(Color.primary)
                .fontWeight(.medium)
        }
    }
}

// MARK: - UIKit Share Sheet Wrapper

struct ShareActivityView: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
