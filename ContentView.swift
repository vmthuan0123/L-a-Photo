import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum EditorTab: String, CaseIterable {
    case presets = "Preset"
    case adjust = "Chỉnh màu"
    case skin = "Chỉnh da"
    case body = "Chỉnh dáng"
    case lut = "LUT / XMP"
    case camera = "Máy ảnh"
    case batch = "Hàng loạt"
}

struct DocumentPickerView: UIViewControllerRepresentable {
    var onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void
        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            if let url = urls.first {
                onPick(url)
            }
        }
    }
}

struct SavedUserPreset: Identifiable, Codable {
    let id: UUID
    let name: String
    let settings: ColorSettings
}

struct ContentView: View {
    @StateObject private var tetherManager = CameraTetherManager()

    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var loadedImages: [UIImage] = []
    @State private var currentIndex: Int = 0

    @State private var settings = ColorSettings.default
    @State private var selectedPresetName: String = "Ảnh gốc"
    @State private var savedPresets: [SavedUserPreset] = []
    @State private var activeLUT: CubeLUTData?
    @State private var previewImage: UIImage?
    @State private var isShowingOriginal = false
    @State private var selectedTab: EditorTab = .presets

    // Zoom & Pan & Swipe states
    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero

    @State private var showDocumentPicker = false
    @State private var statusMessage: String?
    @State private var isExporting = false

    private let savedPresetsKey = "AutoColorSavedUserPresets_v1"

    private var currentOriginal: UIImage? {
        guard loadedImages.indices.contains(currentIndex) else { return nil }
        return loadedImages[currentIndex]
    }

    private var armedRecipeSummary: String {
        if let lut = activeLUT {
            return "\(selectedPresetName) + LUT \(lut.name)"
        }
        return selectedPresetName
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                previewCanvas
                tabBar
                controlsPanel
            }
            .background(Color.black)
            .navigationTitle("AutoColor Nội Bộ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    PhotosPicker(
                        selection: $pickerItems,
                        maxSelectionCount: 30,
                        matching: .images
                    ) {
                        Label("Chọn ảnh", systemImage: "photo.on.rectangle.angled")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            selectedTab = .camera
                        } label: {
                            Image(systemName: tetherManager.isConnected ? "cable.connector.horizontal" : "camera.badge.ellipsis")
                                .foregroundStyle(tetherManager.isConnected ? .green : .yellow)
                        }
                        Button {
                            exportCurrentPhoto()
                        } label: {
                            Label("Lưu", systemImage: "square.and.arrow.down")
                        }
                        .disabled(currentOriginal == nil || isExporting)
                    }
                }
            }
            .onAppear {
                loadSavedPresets()
                tetherManager.onNewPhotoCaptured = { image, fileName in
                    handleCapturedPhoto(image, fileName: fileName)
                }
                tetherManager.startScanning()
            }
            .onChange(of: pickerItems) { newItems in
                loadSelectedPhotos(newItems)
            }
            .onChange(of: settings) { _ in
                refreshPreview()
            }
            .onChange(of: currentIndex) { _ in
                resetZoom()
                refreshPreview()
            }
            .sheet(isPresented: $showDocumentPicker) {
                DocumentPickerView { url in
                    handlePickedURL(url)
                }
            }
            .alert("Thông báo", isPresented: Binding(
                get: { statusMessage != nil },
                set: { if !$0 { statusMessage = nil } }
            )) {
                Button("Đóng", role: .cancel) {}
            } message: {
                Text(statusMessage ?? "")
            }
        }
    }

    private var previewCanvas: some View {
        ZStack {
            Color(white: 0.08)
            if let display = (isShowingOriginal ? currentOriginal : (previewImage ?? currentOriginal)) {
                Image(uiImage: display)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(zoomScale)
                    .offset(panOffset)
                    .padding(8)
                    .clipped()
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        withAnimation(.spring(response: 0.25, dampingFraction: 0.8)) {
                            if zoomScale > 1.05 {
                                resetZoom()
                            } else {
                                zoomScale = 2.5
                                lastZoomScale = 2.5
                            }
                        }
                    }
                    .gesture(
                        MagnificationGesture()
                            .onChanged { value in
                                let next = lastZoomScale * value
                                zoomScale = min(max(next, 1.0), 5.0)
                                if zoomScale <= 1.01 {
                                    panOffset = .zero
                                    lastPanOffset = .zero
                                }
                            }
                            .onEnded { _ in
                                lastZoomScale = zoomScale
                                if zoomScale <= 1.01 {
                                    resetZoom()
                                }
                            }
                    )
                    .simultaneousGesture(
                        DragGesture(minimumDistance: 12)
                            .onChanged { value in
                                if zoomScale > 1.05 {
                                    panOffset = CGSize(
                                        width: lastPanOffset.width + value.translation.width,
                                        height: lastPanOffset.height + value.translation.height
                                    )
                                }
                            }
                            .onEnded { value in
                                if zoomScale > 1.05 {
                                    lastPanOffset = panOffset
                                } else if loadedImages.count > 1 {
                                    // Swipe left/right to switch photos when at 1x zoom
                                    if value.translation.width < -50 && currentIndex < loadedImages.count - 1 {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            currentIndex += 1
                                        }
                                    } else if value.translation.width > 50 && currentIndex > 0 {
                                        withAnimation(.easeInOut(duration: 0.2)) {
                                            currentIndex -= 1
                                        }
                                    }
                                }
                            }
                    )

                // Overlay badges
                VStack {
                    HStack(spacing: 8) {
                        if tetherManager.isConnected {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 8, height: 8)
                                Text(tetherManager.connectedCameraName ?? "USB")
                                    .font(.caption2.bold())
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                        }
                        if loadedImages.count > 1 {
                            Text("\(currentIndex + 1)/\(loadedImages.count)")
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        if zoomScale > 1.05 {
                            Button {
                                withAnimation(.spring(response: 0.25)) { resetZoom() }
                            } label: {
                                Text(String(format: "%.1fx", zoomScale))
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(Color.yellow, in: Capsule())
                                    .foregroundStyle(.black)
                            }
                        }
                        Spacer()
                        Text(isShowingOriginal ? "ẢNH GỐC" : "Giữ xem gốc")
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { _ in isShowingOriginal = true }
                                    .onEnded { _ in isShowingOriginal = false }
                            )
                    }
                    .padding(12)
                    Spacer()
                    if loadedImages.count > 1 && zoomScale <= 1.05 {
                        Text("Vuốt trái/phải đổi ảnh • Chụm 2 ngón để zoom")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(.black.opacity(0.4), in: Capsule())
                            .padding(.bottom, 8)
                    }
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: tetherManager.isConnected ? "cable.connector" : "camera.filters")
                        .font(.system(size: 44))
                        .foregroundStyle(tetherManager.isConnected ? .green : .secondary)
                    Text(
                        tetherManager.isConnected
                        ? "Đã nối \(tetherManager.connectedCameraName ?? "máy ảnh"). Bấm chụp để nhận ảnh ngay!"
                        : "Chọn ảnh hoặc cắm cáp Fujifilm X-T2 để chụp & áp màu trực tiếp"
                    )
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 24)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(EditorTab.allCases, id: \.self) { tab in
                    Button {
                        selectedTab = tab
                    } label: {
                        Text(tab.rawValue)
                            .font(.caption.weight(selectedTab == tab ? .semibold : .regular))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .foregroundStyle(selectedTab == tab ? .yellow : .gray)
                            .overlay(alignment: .bottom) {
                                if selectedTab == tab {
                                    Rectangle()
                                        .fill(Color.yellow)
                                        .frame(height: 2)
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, 8)
        }
        .background(Color(white: 0.12))
    }

    private var controlsPanel: some View {
        Group {
            switch selectedTab {
            case .presets:
                VStack(alignment: .leading, spacing: 10) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(ColorPreset.builtIn) { preset in
                                presetPill(name: preset.name, targetSettings: preset.settings)
                            }
                            ForEach(savedPresets) { userPreset in
                                presetPill(name: userPreset.name, targetSettings: userPreset.settings)
                            }
                        }
                        .padding(.horizontal)
                    }
                    HStack(spacing: 10) {
                        Button {
                            showDocumentPicker = true
                        } label: {
                            Label("Nhập .XMP / .CUBE", systemImage: "folder.badge.plus")
                                .font(.caption.bold())
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .background(Color.yellow, in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.black)
                        }
                        if !savedPresets.isEmpty {
                            Button {
                                savedPresets.removeAll()
                                persistSavedPresets()
                            } label: {
                                Text("Xóa preset nhập")
                                    .font(.caption)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(.red)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical, 12)

            case .adjust:
                ScrollView {
                    VStack(spacing: 12) {
                        sliderRow("Phơi sáng", value: $settings.exposure, range: -2...2)
                        sliderRow("Tương phản", value: $settings.contrast, range: 0.5...1.5)
                        sliderRow("Nhiệt độ màu", value: $settings.temperature, range: -100...100)
                        sliderRow("Sắc thái (Tint)", value: $settings.tint, range: -100...100)
                        sliderRow("Độ bão hòa", value: $settings.saturation, range: 0...2)
                        sliderRow("Độ tươi (Vibrance)", value: $settings.vibrance, range: -1...1)
                        sliderRow("Vùng sáng", value: $settings.highlights, range: 0...1)
                        sliderRow("Vùng tối", value: $settings.shadows, range: -1...1)
                        Button("Đặt lại tất cả") {
                            settings = .default
                            selectedPresetName = "Ảnh gốc"
                            activeLUT = nil
                        }
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.top, 4)
                    }
                    .padding()
                }

            case .skin:
                ScrollView {
                    VStack(spacing: 12) {
                        sliderRow("Làm mịn da", value: $settings.skinSmooth, range: 0...1)
                        sliderRow("Giảm mụn / khuyết điểm", value: $settings.blemishReduce, range: 0...1)
                        sliderRow("Sáng da", value: $settings.skinBrighten, range: 0...1)
                        sliderRow("Tông da (Trắng hồng ↔ Ấm)", value: $settings.skinWarmth, range: -1...1)
                        sliderRow("Giữ nét mắt & tóc", value: $settings.sharpen, range: 0...1)
                        Button("Đặt lại chỉnh da") {
                            settings.skinSmooth = 0
                            settings.blemishReduce = 0
                            settings.skinBrighten = 0
                            settings.skinWarmth = 0
                            settings.sharpen = 0
                        }
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.top, 4)
                    }
                    .padding()
                }

            case .body:
                ScrollView {
                    VStack(spacing: 12) {
                        sliderRow("Kéo dài chân", value: $settings.legStretch, range: 0...1)
                        if settings.legStretch > 0.01 {
                            sliderRow("Vị trí đường kéo chân", value: $settings.legLinePosition, range: 0.40...0.78)
                        }
                        sliderRow("Thon gọn toàn thân", value: $settings.bodySlim, range: 0...1)
                        sliderRow("Thon eo", value: $settings.waistSlim, range: 0...1)
                        if settings.waistSlim > 0.01 {
                            sliderRow("Vị trí vùng eo", value: $settings.waistPosition, range: 0.30...0.70)
                        }
                        sliderRow("Nhỏ mặt", value: $settings.faceSlim, range: 0...1)
                        Button("Đặt lại chỉnh dáng") {
                            settings.legStretch = 0
                            settings.legLinePosition = 0.58
                            settings.bodySlim = 0
                            settings.waistSlim = 0
                            settings.waistPosition = 0.48
                            settings.faceSlim = 0
                        }
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(.top, 4)
                    }
                    .padding()
                }

            case .lut:
                VStack(spacing: 14) {
                    Button {
                        showDocumentPicker = true
                    } label: {
                        Label("Nhập file LUT (.cube) hoặc Lightroom (.xmp)", systemImage: "folder.badge.plus")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.yellow, in: RoundedRectangle(cornerRadius: 12))
                            .foregroundStyle(.black)
                            .font(.subheadline.bold())
                    }
                    if let lut = activeLUT {
                        HStack {
                            Text("LUT đang dùng: \(lut.name)")
                                .font(.footnote)
                                .foregroundStyle(.white)
                            Spacer()
                            Button("Gỡ LUT") {
                                activeLUT = nil
                                refreshPreview()
                            }
                            .font(.footnote)
                            .foregroundStyle(.red)
                        }
                        sliderRow("Cường độ LUT", value: $settings.lutIntensity, range: 0...1)
                    } else {
                        Text("Hỗ trợ 3D LUT .cube và preset Lightroom .xmp (tự lưu vào mục Preset).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()

            case .camera:
                ScrollView {
                    VStack(alignment: .leading, spacing: 9) {
                        HStack {
                            Circle()
                                .fill(tetherManager.isConnected ? Color.green : Color.orange)
                                .frame(width: 10, height: 10)
                            Text(tetherManager.statusText)
                                .font(.caption)
                                .foregroundStyle(.white)
                            Spacer()
                        }

                        Text("Preset đang gắn sẵn: \(armedRecipeSummary)")
                            .font(.caption.bold())
                            .foregroundStyle(.yellow)

                        Text(tetherManager.debugLog)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.cyan)

                        Toggle("Tự áp Preset/LUT khi chụp", isOn: $tetherManager.autoApplyPreset)
                            .font(.footnote)
                            .tint(.yellow)

                        Toggle("Tự lưu ảnh vào Photos (tắt để tự bấm xuất)", isOn: $tetherManager.autoSaveToPhotos)
                            .font(.footnote)
                            .tint(.yellow)

                        HStack(spacing: 10) {
                            Button {
                                tetherManager.startScanning()
                            } label: {
                                Label("Quét cáp USB", systemImage: "arrow.clockwise")
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Color(white: 0.2), in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(.white)
                            }
                            Button {
                                tetherManager.importLatestPhotoFromCamera()
                            } label: {
                                Label("Lấy ảnh mới nhất", systemImage: "tray.and.arrow.down")
                                    .font(.caption.bold())
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 10)
                                    .background(Color.yellow, in: RoundedRectangle(cornerRadius: 10))
                                    .foregroundStyle(.black)
                            }
                            .disabled(!tetherManager.isConnected)
                        }

                        if tetherManager.receivedCount > 0 {
                            Text("Đã nhận qua cáp: \(tetherManager.receivedCount) ảnh")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding()
                }

            case .batch:
                VStack(spacing: 12) {
                    if loadedImages.count > 1 {
                        HStack {
                            Button("Ảnh trước") {
                                currentIndex = max(0, currentIndex - 1)
                            }
                            .disabled(currentIndex == 0)
                            Spacer()
                            Text("Đang xem ảnh \(currentIndex + 1) / \(loadedImages.count)")
                                .font(.footnote)
                            Spacer()
                            Button("Ảnh sau") {
                                currentIndex = min(loadedImages.count - 1, currentIndex + 1)
                            }
                            .disabled(currentIndex >= loadedImages.count - 1)
                        }
                    }
                    Button {
                        exportAllPhotos()
                    } label: {
                        Label(
                            isExporting ? "Đang xuất hàng loạt..." : "Áp công thức & Lưu tất cả (\(loadedImages.count) ảnh)",
                            systemImage: "square.stack.3d.up.fill"
                        )
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color.yellow, in: RoundedRectangle(cornerRadius: 12))
                        .foregroundStyle(.black)
                        .font(.subheadline.bold())
                    }
                    .disabled(loadedImages.isEmpty || isExporting)
                }
                .padding()
            }
        }
        .frame(height: 255)
        .background(Color(white: 0.1))
    }

    private func resetZoom() {
        zoomScale = 1.0
        lastZoomScale = 1.0
        panOffset = .zero
        lastPanOffset = .zero
    }

    private func presetPill(name: String, targetSettings: ColorSettings) -> some View {
        Button {
            settings = targetSettings
            selectedPresetName = name
        } label: {
            Text(name)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    selectedPresetName == name ? Color.yellow : Color(white: 0.18),
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .foregroundStyle(selectedPresetName == name ? .black : .white)
        }
    }

    private func sliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range)
                .tint(.yellow)
        }
    }

    private func handleCapturedPhoto(_ image: UIImage, fileName: String) {
        loadedImages.append(image)
        currentIndex = loadedImages.count - 1

        let appliedSettings = tetherManager.autoApplyPreset ? settings : .default
        let appliedLUT = tetherManager.autoApplyPreset ? activeLUT : nil
        let shouldAutoSave = tetherManager.autoSaveToPhotos

        DispatchQueue.global(qos: .userInitiated).async {
            let rendered = ImageProcessor.shared.render(image: image, settings: appliedSettings, lut: appliedLUT)
            DispatchQueue.main.async {
                self.previewImage = rendered
            }
            if shouldAutoSave {
                self.saveSingleRenderedToPhotos(rendered)
            }
        }
    }

    private func saveSingleRenderedToPhotos(_ rendered: UIImage) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { return }
            guard let jpegData = rendered.jpegData(compressionQuality: 0.95) else { return }
            PHPhotoLibrary.shared().performChanges({
                let req = PHAssetCreationRequest.forAsset()
                req.addResource(with: .photo, data: jpegData, options: nil)
            })
        }
    }

    private func loadSelectedPhotos(_ items: [PhotosPickerItem]) {
        Task {
            var images: [UIImage] = []
            for item in items {
                if let data = try? await item.loadTransferable(type: Data.self),
                   let img = UIImage(data: data) {
                    images.append(img)
                }
            }
            await MainActor.run {
                loadedImages = images
                currentIndex = 0
                resetZoom()
                refreshPreview()
            }
        }
    }

    private func refreshPreview() {
        guard let original = currentOriginal else {
            previewImage = nil
            return
        }
        let currentSettings = settings
        let currentLUT = activeLUT
        DispatchQueue.global(qos: .userInitiated).async {
            let rendered = ImageProcessor.shared.render(image: original, settings: currentSettings, lut: currentLUT)
            DispatchQueue.main.async {
                self.previewImage = rendered
            }
        }
    }

    private func handlePickedURL(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        let baseName = url.deletingPathExtension().lastPathComponent
        do {
            if ext == "cube" {
                activeLUT = try PresetParser.parseCubeLUT(from: url)
                refreshPreview()
                statusMessage = "Đã nạp LUT: \(baseName)"
            } else if ext == "xmp" {
                let parsed = try PresetParser.parseXMP(from: url)
                settings = parsed
                selectedPresetName = baseName
                if !savedPresets.contains(where: { $0.name == baseName }) {
                    savedPresets.append(SavedUserPreset(id: UUID(), name: baseName, settings: parsed))
                    persistSavedPresets()
                }
                refreshPreview()
                statusMessage = "Đã nạp và lưu preset: \(baseName)"
            } else {
                statusMessage = "File \(url.lastPathComponent) chưa hỗ trợ — hãy chọn file đuôi .cube hoặc .xmp."
            }
        } catch {
            statusMessage = "Lỗi đọc file: \(error.localizedDescription)"
        }
    }

    private func loadSavedPresets() {
        guard let data = UserDefaults.standard.data(forKey: savedPresetsKey),
              let decoded = try? JSONDecoder().decode([SavedUserPreset].self, from: data) else {
            return
        }
        savedPresets = decoded
    }

    private func persistSavedPresets() {
        if let data = try? JSONEncoder().encode(savedPresets) {
            UserDefaults.standard.set(data, forKey: savedPresetsKey)
        }
    }

    private func exportCurrentPhoto() {
        guard let original = currentOriginal else { return }
        saveBatch([original])
    }

    private func exportAllPhotos() {
        guard !loadedImages.isEmpty else { return }
        saveBatch(loadedImages)
    }

    private func saveBatch(_ images: [UIImage]) {
        isExporting = true
        let currentSettings = settings
        let currentLUT = activeLUT

        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                DispatchQueue.main.async {
                    isExporting = false
                    statusMessage = "Chưa có quyền lưu vào Thư viện ảnh (Photos)."
                }
                return
            }

            DispatchQueue.global(qos: .userInitiated).async {
                var savedCount = 0
                for img in images {
                    let rendered = ImageProcessor.shared.render(image: img, settings: currentSettings, lut: currentLUT)
                    if let jpegData = rendered.jpegData(compressionQuality: 0.95) {
                        let semaphore = DispatchSemaphore(value: 0)
                        PHPhotoLibrary.shared().performChanges({
                            let req = PHAssetCreationRequest.forAsset()
                            req.addResource(with: .photo, data: jpegData, options: nil)
                        }) { success, _ in
                            if success { savedCount += 1 }
                            semaphore.signal()
                        }
                        semaphore.wait()
                    }
                }
                DispatchQueue.main.async {
                    isExporting = false
                    statusMessage = "Đã xuất thành công \(savedCount)/\(images.count) ảnh vào Thư viện Photos."
                }
            }
        }
    }
}
