import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum EditorTab: String, CaseIterable {
    case presets = "Preset"
    case adjust = "Chỉnh màu"
    case lut = "LUT / XMP"
    case batch = "Hàng loạt"
}

struct ContentView: View {
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var loadedImages: [UIImage] = []
    @State private var currentIndex: Int = 0

    @State private var settings = ColorSettings.default
    @State private var activeLUT: CubeLUTData?
    @State private var previewImage: UIImage?
    @State private var isShowingOriginal = false
    @State private var selectedTab: EditorTab = .presets

    @State private var showFileImporter = false
    @State private var statusMessage: String?
    @State private var isExporting = false

    private var currentOriginal: UIImage? {
        guard loadedImages.indices.contains(currentIndex) else { return nil }
        return loadedImages[currentIndex]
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
                    Button {
                        exportCurrentPhoto()
                    } label: {
                        Label("Lưu", systemImage: "square.and.arrow.down")
                    }
                    .disabled(currentOriginal == nil || isExporting)
                }
            }
            .onChange(of: pickerItems) { newItems in
                loadSelectedPhotos(newItems)
            }
            .onChange(of: settings) { _ in
                refreshPreview()
            }
            .onChange(of: currentIndex) { _ in
                refreshPreview()
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.data, .xml, .plainText],
                allowsMultipleSelection: false
            ) { result in
                handleFileImport(result)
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
                    .padding(8)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { _ in isShowingOriginal = true }
                            .onEnded { _ in isShowingOriginal = false }
                    )
                VStack {
                    HStack {
                        if loadedImages.count > 1 {
                            Text("Ảnh \(currentIndex + 1)/\(loadedImages.count)")
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.ultraThinMaterial, in: Capsule())
                        }
                        Spacer()
                        Text(isShowingOriginal ? "ẢNH GỐC" : "Giữ để xem gốc")
                            .font(.caption.bold())
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.ultraThinMaterial, in: Capsule())
                    }
                    .padding(12)
                    Spacer()
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "camera.filters")
                        .font(.system(size: 44))
                        .foregroundStyle(.secondary)
                    Text("Chọn 1 hoặc nhiều ảnh để bắt đầu chỉnh màu")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var tabBar: some View {
        HStack(spacing: 0) {
            ForEach(EditorTab.allCases, id: \.self) { tab in
                Button {
                    selectedTab = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.footnote.weight(selectedTab == tab ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .foregroundStyle(selectedTab == tab ? .yellow : .gray)
                }
            }
        }
        .background(Color(white: 0.12))
    }

    private var controlsPanel: some View {
        Group {
            switch selectedTab {
            case .presets:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 12) {
                        ForEach(ColorPreset.builtIn) { preset in
                            Button {
                                settings = preset.settings
                            } label: {
                                Text(preset.name)
                                    .font(.subheadline.weight(.medium))
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 12)
                                    .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 12))
                                    .foregroundStyle(.white)
                            }
                        }
                    }
                    .padding()
                }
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
                        sliderRow("Làm mịn da", value: $settings.skinSmooth, range: 0...1)
                        Button("Đặt lại mặc định") {
                            settings = .default
                            activeLUT = nil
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
                        showFileImporter = true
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
                        Text("Hỗ trợ 3D LUT .cube và preset Lightroom .xmp.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding()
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
        .frame(height: 230)
        .background(Color(white: 0.1))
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

    private func handleFileImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let ext = url.pathExtension.lowercased()
            do {
                if ext == "cube" {
                    activeLUT = try PresetParser.parseCubeLUT(from: url)
                    refreshPreview()
                    statusMessage = "Đã nạp LUT: \(activeLUT?.name ?? "")"
                } else if ext == "xmp" {
                    settings = try PresetParser.parseXMP(from: url)
                    statusMessage = "Đã áp dụng preset Lightroom (.xmp)."
                } else {
                    statusMessage = "Vui lòng chọn file có đuôi .cube hoặc .xmp."
                }
            } catch {
                statusMessage = "Lỗi đọc file: \(error.localizedDescription)"
            }
        case .failure(let error):
            statusMessage = "Không thể mở file: \(error.localizedDescription)"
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
