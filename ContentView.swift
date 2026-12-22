import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum EditorTab: String, CaseIterable {
    case presets = "Preset"
    case adjust = "Chỉnh màu"
    case skin = "Màu da"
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
    @State private var undoStack: [ColorSettings] = []
    @State private var redoStack: [ColorSettings] = []
    @State private var sliderStartSnapshot: ColorSettings?

    @State private var selectedPresetName: String = "Ảnh gốc"
    @State private var selectedSkinStyle: String = "Sáng trong – hồng đào"
    @State private var savedPresets: [SavedUserPreset] = []
    @State private var activeLUT: CubeLUTData?
    @State private var previewImage: UIImage?
    @State private var aiSubjectDetected: Bool = false
    @State private var aiFaceDetected: Bool = false
    @State private var isShowingOriginal = false
    @State private var selectedTab: EditorTab = .presets

    @State private var zoomScale: CGFloat = 1.0
    @State private var lastZoomScale: CGFloat = 1.0
    @State private var panOffset: CGSize = .zero
    @State private var lastPanOffset: CGSize = .zero

    @State private var showDocumentPicker = false
    @State private var applyPresetToLiveView = true
    @State private var showLiveViewGrid = true
    @State private var mirrorLiveView = false
    @State private var showFullscreenMonitor = false
    @State private var renderedLiveViewFrame: UIImage?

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
                                .foregroundStyle(tetherManager.isConnected ? Color.green : Color.orange)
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
            .fullScreenCover(isPresented: $showFullscreenMonitor) {
                fullscreenMonitorView
            }
            .onChange(of: tetherManager.liveViewFrame) { newFrame in
                updateLiveViewDisplay(newFrame)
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
            if tetherManager.isLiveViewActive {
                liveViewCanvasContent
            } else if let display = (isShowingOriginal ? currentOriginal : (previewImage ?? currentOriginal)) {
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

                previewOverlays
            } else {
                emptyCanvasView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var liveViewCanvasContent: some View {
        ZStack {
            if let lvImage = (applyPresetToLiveView ? (renderedLiveViewFrame ?? tetherManager.liveViewFrame) : tetherManager.liveViewFrame) {
                Image(uiImage: lvImage)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(x: mirrorLiveView ? -zoomScale : zoomScale, y: zoomScale)
                    .offset(panOffset)
                    .clipped()
                    .overlay {
                        if showLiveViewGrid {
                            ruleOfThirdsGrid
                        }
                    }
            } else {
                VStack(spacing: 10) {
                    ProgressView()
                        .tint(.orange)
                    Text(tetherManager.liveViewStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                }
            }

            VStack {
                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 8, height: 8)
                        Text(tetherManager.liveViewFPS > 0 ? "LIVE • \(tetherManager.liveViewFPS) FPS" : "LIVE VIEW")
                            .font(.caption2.bold())
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Button {
                        showFullscreenMonitor = true
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.caption.bold())
                            .padding(8)
                            .background(.ultraThinMaterial, in: Circle())
                            .foregroundStyle(.white)
                    }
                }
                .padding(12)

                Spacer()

                HStack(spacing: 12) {
                    Button {
                        tetherManager.stopLiveView()
                    } label: {
                        Label("Tắt Live", systemImage: "stop.circle.fill")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.red.opacity(0.85), in: Capsule())
                            .foregroundStyle(.white)
                    }

                    Spacer()

                    Button {
                        tetherManager.triggerRemoteShutter()
                    } label: {
                        Image(systemName: "camera.shutter.button.fill")
                            .font(.system(size: 28))
                            .foregroundStyle(.white)
                            .padding(6)
                            .background(Color.orange, in: Circle())
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }
        }
    }

    private var ruleOfThirdsGrid: some View {
        GeometryReader { geo in
            Path { path in
                let w = geo.size.width
                let h = geo.size.height
                path.move(to: CGPoint(x: w / 3, y: 0))
                path.addLine(to: CGPoint(x: w / 3, y: h))
                path.move(to: CGPoint(x: 2 * w / 3, y: 0))
                path.addLine(to: CGPoint(x: 2 * w / 3, y: h))
                path.move(to: CGPoint(x: 0, y: h / 3))
                path.addLine(to: CGPoint(x: w, y: h / 3))
                path.move(to: CGPoint(x: 0, y: 2 * h / 3))
                path.addLine(to: CGPoint(x: w, y: 2 * h / 3))
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.8)
        }
        .allowsHitTesting(false)
    }

    private var fullscreenMonitorView: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let lvImage = (applyPresetToLiveView ? (renderedLiveViewFrame ?? tetherManager.liveViewFrame) : tetherManager.liveViewFrame) {
                Image(uiImage: lvImage)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(x: mirrorLiveView ? -1 : 1, y: 1)
                    .overlay {
                        if showLiveViewGrid {
                            ruleOfThirdsGrid
                        }
                    }
                    .ignoresSafeArea()
            } else {
                VStack(spacing: 12) {
                    ProgressView().tint(.orange)
                    Text(tetherManager.liveViewStatus)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            VStack {
                HStack {
                    HStack(spacing: 6) {
                        Circle().fill(Color.red).frame(width: 8, height: 8)
                        Text(tetherManager.liveViewFPS > 0 ? "X-T2 MONITOR • \(tetherManager.liveViewFPS) FPS" : "X-T2 MONITOR")
                            .font(.caption.bold())
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Button {
                        showFullscreenMonitor = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.white)
                    }
                }
                .padding()

                Spacer()

                HStack(spacing: 16) {
                    Button {
                        showLiveViewGrid.toggle()
                    } label: {
                        Image(systemName: "grid")
                            .padding(10)
                            .background(showLiveViewGrid ? Color.orange : Color(white: 0.2), in: Circle())
                            .foregroundStyle(showLiveViewGrid ? Color.black : Color.white)
                    }

                    Button {
                        mirrorLiveView.toggle()
                    } label: {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                            .padding(10)
                            .background(mirrorLiveView ? Color.orange : Color(white: 0.2), in: Circle())
                            .foregroundStyle(mirrorLiveView ? Color.black : Color.white)
                    }

                    Button {
                        applyPresetToLiveView.toggle()
                    } label: {
                        Text(applyPresetToLiveView ? "LUT ON" : "GỐC")
                            .font(.caption.bold())
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .background(applyPresetToLiveView ? Color.orange : Color(white: 0.2), in: Capsule())
                            .foregroundStyle(applyPresetToLiveView ? Color.black : Color.white)
                    }

                    Spacer()

                    Button {
                        tetherManager.triggerRemoteShutter()
                    } label: {
                        Image(systemName: "camera.shutter.button.fill")
                            .font(.system(size: 36))
                            .foregroundStyle(.white)
                            .padding(8)
                            .background(Color.orange, in: Circle())
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 20)
            }
        }
        .statusBarHidden(true)
    }

    private func updateLiveViewDisplay(_ frame: UIImage?) {
        guard let frame = frame else {
            renderedLiveViewFrame = nil
            return
        }
        if !applyPresetToLiveView {
            renderedLiveViewFrame = frame
            return
        }
        let currentSettings = settings
        let currentLUT = activeLUT
        DispatchQueue.global(qos: .userInteractive).async {
            let fast = ImageProcessor.shared.renderFastLiveView(image: frame, settings: currentSettings, lut: currentLUT)
            DispatchQueue.main.async {
                self.renderedLiveViewFrame = fast
            }
        }
    }

    private var previewOverlays: some View {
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
                            .background(Color.orange, in: Capsule())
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

            HStack(spacing: 16) {
                Button {
                    performUndo()
                } label: {
                    Image(systemName: "arrow.uturn.backward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                        .foregroundStyle(undoStack.isEmpty ? Color.gray.opacity(0.45) : Color.white)
                }
                .disabled(undoStack.isEmpty)

                Button {
                    performRedo()
                } label: {
                    Image(systemName: "arrow.uturn.forward")
                        .font(.system(size: 16, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .background(.ultraThinMaterial, in: Circle())
                        .foregroundStyle(redoStack.isEmpty ? Color.gray.opacity(0.45) : Color.white)
                }
                .disabled(redoStack.isEmpty)

                Spacer()

                if aiSubjectDetected {
                    Label("AI Chủ thể", systemImage: "person.fill.checkmark")
                        .font(.caption2.bold())
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(Color.green.opacity(0.25), in: Capsule())
                        .foregroundStyle(.green)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
    }

    private var emptyCanvasView: some View {
        VStack(spacing: 12) {
            Image(systemName: tetherManager.isConnected ? "cable.connector" : "camera.filters")
                .font(.system(size: 44))
                .foregroundStyle(tetherManager.isConnected ? Color.green : Color.secondary)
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
                            .foregroundStyle(selectedTab == tab ? Color.orange : Color.gray)
                            .overlay(alignment: .bottom) {
                                if selectedTab == tab {
                                    Rectangle()
                                        .fill(Color.orange)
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
            case .presets: presetsPanel
            case .adjust: adjustPanel
            case .skin: skinPanel
            case .body: bodyPanel
            case .lut: lutPanel
            case .camera: cameraPanel
            case .batch: batchPanel
            }
        }
        .frame(height: 270)
        .background(Color(white: 0.1))
    }

    private var presetsPanel: some View {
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
                        .background(Color.orange, in: RoundedRectangle(cornerRadius: 10))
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
    }

    private var adjustPanel: some View {
        ScrollView {
            VStack(spacing: 12) {
                decimalSliderRow("Phơi sáng", value: $settings.exposure, range: -2...2)
                decimalSliderRow("Tương phản", value: $settings.contrast, range: 0.5...1.5)
                decimalSliderRow("Nhiệt độ màu", value: $settings.temperature, range: -100...100)
                decimalSliderRow("Sắc thái (Tint)", value: $settings.tint, range: -100...100)
                decimalSliderRow("Độ bão hòa", value: $settings.saturation, range: 0...2)
                decimalSliderRow("Độ tươi (Vibrance)", value: $settings.vibrance, range: -1...1)
                decimalSliderRow("Vùng sáng", value: $settings.highlights, range: 0...1)
                decimalSliderRow("Vùng tối", value: $settings.shadows, range: -1...1)
                Button("Đặt lại tất cả") {
                    pushUndoSnapshot()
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
    }

    private var skinPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                skinHeaderSection
                skinCoreSlidersGroup1
                skinCoreSlidersGroup2
                skinFreqSlidersGroup
            }
            .padding()
        }
    }

    private var skinHeaderSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Màu da tự động (AI Chủ thể)")
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Text(
                        aiSubjectDetected
                        ? "AI đã tách chủ thể — chỉ chỉnh trên vùng da, giữ nguyên 100% nền."
                        : (currentOriginal == nil
                            ? "Chọn ảnh chân dung để AI nhận diện chủ thể & vùng da."
                            : "AI chưa phát hiện người trong ảnh nên không chỉnh nền.")
                    )
                    .font(.caption2)
                    .foregroundStyle(aiSubjectDetected ? Color.green : Color.secondary)
                }
                Spacer()
                Toggle("", isOn: Binding(
                    get: { settings.skinAutoEnabled },
                    set: { newVal in
                        pushUndoSnapshot()
                        settings.skinAutoEnabled = newVal
                    }
                ))
                .labelsHidden()
                .tint(.orange)
            }

            HStack(spacing: 0) {
                skinModeButton("Sáng trong – hồng đào") {
                    applySkinPreset(
                        style: "Sáng trong – hồng đào",
                        master: 75, smooth: 70, tone: -25, even: 50,
                        bright: 24, sat: -5, glow: 18, shine: 20, dark: 25,
                        contrast: 8, fine: -20, mid: 50, coarse: 25
                    )
                }
                skinModeButton("Tự nhiên") {
                    applySkinPreset(
                        style: "Tự nhiên",
                        master: 65, smooth: 45, tone: 0, even: 30,
                        bright: 10, sat: 0, glow: 5, shine: 15, dark: 15,
                        contrast: 5, fine: -10, mid: 30, coarse: 10
                    )
                }
            }
            .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 8) {
                quickSkinPill("Mặc định") {
                    pushUndoSnapshot()
                    resetSkinOnly()
                }
                quickSkinPill("Da sứ Hàn / Trung") {
                    applySkinPreset(
                        style: "Da sứ Hàn / Trung",
                        master: 85, smooth: 85, tone: -35, even: 65,
                        bright: 38, sat: -12, glow: 25, shine: 25, dark: 35,
                        contrast: 6, fine: -30, mid: 60, coarse: 35
                    )
                }
                quickSkinPill("Hồng tự nhiên") {
                    applySkinPreset(
                        style: "Hồng tự nhiên",
                        master: 70, smooth: 55, tone: -18, even: 40,
                        bright: 15, sat: 8, glow: 12, shine: 15, dark: 20,
                        contrast: 10, fine: -15, mid: 40, coarse: 15
                    )
                }
            }
        }
    }

    private var skinCoreSlidersGroup1: some View {
        VStack(spacing: 10) {
            intSliderRow("Mức độ", value: $settings.skinMasterLevel, range: 0...100)
            intSliderRow("Làm mịn da", value: $settings.skinSmooth, range: 0...100)
            intSliderRow("Sắc da (Hồng ↔ Vàng)", value: $settings.skinToneShift, range: -100...100)
            intSliderRow("Đều màu", value: $settings.skinEvenness, range: 0...100)
            intSliderRow("Độ sáng da", value: $settings.skinBrighten, range: -100...100)
        }
    }

    private var skinCoreSlidersGroup2: some View {
        VStack(spacing: 10) {
            intSliderRow("Độ đậm màu da", value: $settings.skinSaturation, range: -100...100)
            intSliderRow("Glow da", value: $settings.skinGlow, range: 0...100)
            intSliderRow("Giảm bóng dầu", value: $settings.skinReduceShine, range: 0...100)
            intSliderRow("Giảm quầng thâm", value: $settings.skinDarkCircles, range: 0...100)
            intSliderRow("Tương phản da", value: $settings.skinContrast, range: -100...100)
        }
    }

    private var skinFreqSlidersGroup: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("LÀM MỊN 3 DẢI TẦN SỐ")
                .font(.caption2.bold())
                .foregroundStyle(.secondary)
                .padding(.top, 4)

            intSliderRow("Chi tiết mịn", value: $settings.skinFineDetail, range: -100...100)
            intSliderRow("Dải giữa (mụn, sần)", value: $settings.skinMidBand, range: -100...100)
            intSliderRow("Dải thô (loang)", value: $settings.skinCoarseBand, range: -100...100)
            intSliderRow("Vùng tối da", value: $settings.skinShadows, range: -100...100)
            intSliderRow("Vùng sáng da", value: $settings.skinHighlights, range: -100...100)
            intSliderRow("Độ mềm viền", value: $settings.skinMaskFeather, range: 0...100)
        }
    }

    private var bodyPanel: some View {
        ScrollView {
            VStack(spacing: 12) {
                decimalSliderRow("Kéo dài chân", value: $settings.legStretch, range: 0...1)
                if settings.legStretch > 0.01 {
                    decimalSliderRow("Vị trí đường kéo chân", value: $settings.legLinePosition, range: 0.40...0.78)
                }
                decimalSliderRow("Thon gọn toàn thân", value: $settings.bodySlim, range: 0...1)
                decimalSliderRow("Thon eo", value: $settings.waistSlim, range: 0...1)
                if settings.waistSlim > 0.01 {
                    decimalSliderRow("Vị trí vùng eo", value: $settings.waistPosition, range: 0.30...0.70)
                }
                decimalSliderRow("Nhỏ mặt", value: $settings.faceSlim, range: 0...1)
                Button("Đặt lại chỉnh dáng") {
                    pushUndoSnapshot()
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
    }

    private var lutPanel: some View {
        VStack(spacing: 14) {
            Button {
                showDocumentPicker = true
            } label: {
                Label("Nhập file LUT (.cube) hoặc Lightroom (.xmp)", systemImage: "folder.badge.plus")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.orange, in: RoundedRectangle(cornerRadius: 12))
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
                decimalSliderRow("Cường độ LUT", value: $settings.lutIntensity, range: 0...1)
            } else {
                Text("Hỗ trợ 3D LUT .cube và preset Lightroom .xmp (tự lưu vào mục Preset).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
    }

    private var cameraPanel: some View {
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
                    .foregroundStyle(.orange)

                Text(tetherManager.debugLog)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.cyan)

                Toggle("Tự áp Preset/LUT khi chụp", isOn: $tetherManager.autoApplyPreset)
                    .font(.footnote)
                    .tint(.orange)

                Toggle("Tự lưu ảnh vào Photos (tắt để tự bấm xuất)", isOn: $tetherManager.autoSaveToPhotos)
                    .font(.footnote)
                    .tint(.orange)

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
                            .background(Color.orange, in: RoundedRectangle(cornerRadius: 10))
                            .foregroundStyle(.black)
                    }
                    .disabled(!tetherManager.isConnected)
                }

                HStack(spacing: 10) {
                    Button {
                        if tetherManager.isLiveViewActive {
                            tetherManager.stopLiveView()
                        } else {
                            tetherManager.startLiveView()
                        }
                    } label: {
                        Label(
                            tetherManager.isLiveViewActive ? "Tắt Monitor Live View" : "Bật Monitor Live View",
                            systemImage: tetherManager.isLiveViewActive ? "video.slash.fill" : "video.fill"
                        )
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(tetherManager.isLiveViewActive ? Color.red : Color.green, in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(.white)
                    }
                    .disabled(!tetherManager.isConnected)

                    if tetherManager.isLiveViewActive {
                        Button {
                            showFullscreenMonitor = true
                        } label: {
                            Label("Toàn màn", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.caption.bold())
                                .padding(.horizontal, 12)
                                .padding(.vertical, 10)
                                .background(Color(white: 0.22), in: RoundedRectangle(cornerRadius: 10))
                                .foregroundStyle(.white)
                        }
                    }
                }

                Toggle("Áp màu Preset/LUT lên Live View", isOn: $applyPresetToLiveView)
                    .font(.footnote)
                    .tint(.orange)

                HStack(spacing: 12) {
                    Toggle("Lưới 1/3", isOn: $showLiveViewGrid)
                        .font(.footnote)
                        .tint(.orange)
                    Toggle("Lật gương", isOn: $mirrorLiveView)
                        .font(.footnote)
                        .tint(.orange)
                }

                if tetherManager.receivedCount > 0 {
                    Text("Đã nhận qua cáp: \(tetherManager.receivedCount) ảnh")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding()
        }
    }

    private var batchPanel: some View {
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
                .background(Color.orange, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.black)
                .font(.subheadline.bold())
            }
            .disabled(loadedImages.isEmpty || isExporting)
        }
        .padding()
    }

    // MARK: - Undo / Redo Helpers

    private func pushUndoSnapshot(_ snapshot: ColorSettings? = nil) {
        let stateToSave = snapshot ?? settings
        if undoStack.last != stateToSave {
            undoStack.append(stateToSave)
            if undoStack.count > 40 {
                undoStack.removeFirst()
            }
            redoStack.removeAll()
        }
    }

    private func performUndo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(settings)
        settings = previous
    }

    private func performRedo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(settings)
        settings = next
    }

    // MARK: - Skin Preset Helpers

    private func skinModeButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(
                    selectedSkinStyle == title ? Color.orange : Color.clear,
                    in: RoundedRectangle(cornerRadius: 10)
                )
                .foregroundStyle(selectedSkinStyle == title ? Color.black : Color.white)
        }
    }

    private func quickSkinPill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(selectedSkinStyle == title ? Color.orange : Color.gray.opacity(0.35), lineWidth: 1)
                )
                .foregroundStyle(.white)
        }
    }

    private func applySkinPreset(
        style: String,
        master: Double, smooth: Double, tone: Double, even: Double,
        bright: Double, sat: Double, glow: Double, shine: Double, dark: Double,
        contrast: Double, fine: Double, mid: Double, coarse: Double
    ) {
        pushUndoSnapshot()
        selectedSkinStyle = style
        settings.skinAutoEnabled = true
        settings.skinMasterLevel = master
        settings.skinSmooth = smooth
        settings.skinToneShift = tone
        settings.skinEvenness = even
        settings.skinBrighten = bright
        settings.skinSaturation = sat
        settings.skinGlow = glow
        settings.skinReduceShine = shine
        settings.skinDarkCircles = dark
        settings.skinContrast = contrast
        settings.skinFineDetail = fine
        settings.skinMidBand = mid
        settings.skinCoarseBand = coarse
    }

    private func resetSkinOnly() {
        selectedSkinStyle = "Mặc định"
        settings.skinMasterLevel = 70
        settings.skinSmooth = 0
        settings.skinToneShift = 0
        settings.skinEvenness = 0
        settings.skinBrighten = 0
        settings.skinSaturation = 0
        settings.skinGlow = 0
        settings.skinReduceShine = 0
        settings.skinDarkCircles = 0
        settings.skinContrast = 0
        settings.skinFineDetail = 0
        settings.skinMidBand = 0
        settings.skinCoarseBand = 0
        settings.skinShadows = 0
        settings.skinHighlights = 0
        settings.skinMaskFeather = 50
    }

    // MARK: - UI Controls

    private func resetZoom() {
        zoomScale = 1.0
        lastZoomScale = 1.0
        panOffset = .zero
        lastPanOffset = .zero
    }

    private func presetPill(name: String, targetSettings: ColorSettings) -> some View {
        Button {
            pushUndoSnapshot()
            settings = targetSettings
            selectedPresetName = name
        } label: {
            Text(name)
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(
                    selectedPresetName == name ? Color.orange : Color(white: 0.18),
                    in: RoundedRectangle(cornerRadius: 12)
                )
                .foregroundStyle(selectedPresetName == name ? Color.black : Color.white)
        }
    }

    private func decimalSliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption)
                Spacer()
                Text(String(format: "%.2f", value.wrappedValue))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Slider(value: value, in: range, onEditingChanged: handleSliderEditing)
                .tint(.orange)
        }
    }

    private func intSliderRow(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 10) {
            Text(title)
                .font(.caption)
                .frame(width: 115, alignment: .leading)
                .lineLimit(1)
            Slider(value: value, in: range, step: 1, onEditingChanged: handleSliderEditing)
                .tint(.orange)
            Text(formatSignedInt(value.wrappedValue, isSigned: range.lowerBound < 0))
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 38, alignment: .trailing)
        }
    }

    private func formatSignedInt(_ val: Double, isSigned: Bool) -> String {
        let i = Int(val.rounded())
        if isSigned && i > 0 { return "+\(i)" }
        return "\(i)"
    }

    private func handleSliderEditing(_ isEditing: Bool) {
        if isEditing {
            if sliderStartSnapshot == nil {
                sliderStartSnapshot = settings
            }
        } else {
            if let start = sliderStartSnapshot, start != settings {
                pushUndoSnapshot(start)
            }
            sliderStartSnapshot = nil
        }
    }

    // MARK: - Image Processing & Export

    private func handleCapturedPhoto(_ image: UIImage, fileName: String) {
        loadedImages.append(image)
        currentIndex = loadedImages.count - 1

        let appliedSettings = tetherManager.autoApplyPreset ? settings : .default
        let appliedLUT = tetherManager.autoApplyPreset ? activeLUT : nil
        let shouldAutoSave = tetherManager.autoSaveToPhotos

        DispatchQueue.global(qos: .userInitiated).async {
            let (rendered, subject) = ImageProcessor.shared.render(image: image, settings: appliedSettings, lut: appliedLUT)
            DispatchQueue.main.async {
                self.previewImage = rendered
                self.aiSubjectDetected = subject.hasPerson
                self.aiFaceDetected = subject.hasFace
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
            aiSubjectDetected = false
            aiFaceDetected = false
            return
        }
        let currentSettings = settings
        let currentLUT = activeLUT
        DispatchQueue.global(qos: .userInitiated).async {
            let (rendered, subject) = ImageProcessor.shared.render(image: original, settings: currentSettings, lut: currentLUT)
            DispatchQueue.main.async {
                self.previewImage = rendered
                self.aiSubjectDetected = subject.hasPerson
                self.aiFaceDetected = subject.hasFace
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
                pushUndoSnapshot()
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
                    let (rendered, _) = ImageProcessor.shared.render(image: img, settings: currentSettings, lut: currentLUT)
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
