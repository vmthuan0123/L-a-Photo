import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

enum EditorTab: String, CaseIterable {
    case presets = "Preset"
    case adjust = "Chỉnh màu"
    case skin = "Màu da"
    case body = "Nắn dáng"
    case lut = "LUT / XMP"
    case camera = "Máy ảnh"
    case batch = "Hàng loạt"
}


enum ColorSubTab: String, CaseIterable {
    case basic = "Cơ bản"
    case curve = "Đường cong"
    case regional = "Theo vùng"
    case detail = "Chi tiết"
    case effects = "Hiệu ứng"
    case crop = "Cắt · Xoay"
}


enum ManualBrushTool: String, CaseIterable {
    case push = "Đẩy"
    case pinch = "Thu"
    case bloat = "Phồng"
    case restore = "Trả lại"
    case lock = "Khoá"
    case unlock = "Mở khoá"

    var iconName: String {
        switch self {
        case .push: return "arrow.up.and.down.and.arrow.left.and.right"
        case .pinch: return "arrow.down.forward.and.arrow.up.backward"
        case .bloat: return "arrow.up.left.and.arrow.down.right"
        case .restore: return "arrow.uturn.backward"
        case .lock: return "lock"
        case .unlock: return "lock.open"
        }
    }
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

final class RealtimeRenderCoordinator {
    static let shared = RealtimeRenderCoordinator()
    private let renderQueue = DispatchQueue(label: "com.internal.autocolor.render", qos: .userInteractive)
    private let aiQueue = DispatchQueue(label: "com.internal.autocolor.ai", qos: .utility)
    private let lock = NSLock()
    private var latestToken: Int = 0
    private var cachedSourceKey: ObjectIdentifier?
    private var cachedProxy: UIImage?

    private init() {}

    func proxy(for original: UIImage) -> UIImage {
        let key = ObjectIdentifier(original)
        lock.lock()
        if cachedSourceKey == key, let existing = cachedProxy {
            lock.unlock()
            return existing
        }
        lock.unlock()

        let built = ImageProcessor.shared.makePreviewProxy(from: original, maxSide: 1280.0)
        lock.lock()
        cachedSourceKey = key
        cachedProxy = built
        lock.unlock()
        return built
    }

    func prewarmAI(for original: UIImage, completion: @escaping (SubjectAnalysisResult) -> Void) {
        aiQueue.async {
            let p = self.proxy(for: original)
            let analysis = ImageProcessor.shared.analyzeSubject(for: p)
            DispatchQueue.main.async {
                completion(analysis)
            }
        }
    }

    func schedulePreviewRender(
        original: UIImage,
        settings: ColorSettings,
        lut: CubeLUTData?,
        completion: @escaping (UIImage, SubjectAnalysisResult) -> Void
    ) {
        lock.lock()
        latestToken += 1
        let myToken = latestToken
        lock.unlock()

        renderQueue.async {
            self.lock.lock()
            let current = self.latestToken
            self.lock.unlock()
            guard myToken == current else { return }

            let p = self.proxy(for: original)
            let (rendered, subject) = ImageProcessor.shared.render(
                image: p,
                settings: settings,
                lut: lut,
                allowAnalysis: false
            )

            self.lock.lock()
            let stillLatest = (myToken == self.latestToken)
            self.lock.unlock()
            guard stillLatest else { return }

            DispatchQueue.main.async {
                completion(rendered, subject)
            }
        }
    }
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
    @State private var lastSubjectAnalysis: SubjectAnalysisResult? = nil
    @State private var detectedSceneSummary: String = ""
    @State private var aiEngineBadge: String = CoreMLModelManager.shared.activeEngineLabel
    @State private var showAIOverlay: Bool = false
    @State private var isShowingOriginal = false
    @State private var selectedTab: EditorTab = .presets
    @State private var selectedColorSubTab: ColorSubTab = .basic
    @State private var regionalTargetIsSubject: Bool = true
    @State private var isRunningAIAuto: Bool = false
    @State private var activeBrushTool: ManualBrushTool? = nil
    @State private var brushSize: Double = 6.0
    @State private var brushStrength: Double = 50.0
    @State private var lockedRegions: [CGPoint] = []
    @State private var brushCursorPoint: CGPoint? = nil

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
            .onChange(of: selectedTab) { newTab in
                if newTab != .body {
                    activeBrushTool = nil
                    brushCursorPoint = nil
                }
            }
            .onChange(of: currentIndex) { _ in
                resetZoom()
                refreshPreview()
                prewarmCurrentPhotoAI()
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

                if showAIOverlay, let analysis = lastSubjectAnalysis, !isShowingOriginal {
                    aiDiagnosticOverlay(image: display, analysis: analysis)
                        .scaleEffect(zoomScale)
                        .offset(panOffset)
                        .allowsHitTesting(false)
                }

                if selectedTab == .body, activeBrushTool != nil {
                    liquifyTouchOverlay(image: display)
                }
                previewOverlays
            } else {
                emptyCanvasView
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func aiDiagnosticOverlay(image: UIImage, analysis: SubjectAnalysisResult) -> some View {
        GeometryReader { geo in
            Canvas { ctx, size in
                let ext = analysis.imageExtent
                guard ext.width > 1, ext.height > 1 else { return }
                let pad: CGFloat = 8
                let availW = max(1, size.width - pad * 2)
                let availH = max(1, size.height - pad * 2)
                let imgAspect = ext.width / ext.height
                let viewAspect = availW / availH

                let fitW: CGFloat
                let fitH: CGFloat
                if imgAspect > viewAspect {
                    fitW = availW
                    fitH = availW / imgAspect
                } else {
                    fitH = availH
                    fitW = availH * imgAspect
                }
                let originX = (size.width - fitW) * 0.5
                let originY = (size.height - fitH) * 0.5

                func toView(_ pt: CGPoint) -> CGPoint {
                    let nx = pt.x / ext.width
                    let ny = 1.0 - (pt.y / ext.height)
                    return CGPoint(x: originX + nx * fitW, y: originY + ny * fitH)
                }

                // Draw detected body skeletons & waist markers
                let bonePairs: [(String, String)] = [
                    ("neck", "leftShoulder"), ("neck", "rightShoulder"),
                    ("leftShoulder", "leftElbow"), ("leftElbow", "leftWrist"),
                    ("rightShoulder", "rightElbow"), ("rightElbow", "rightWrist"),
                    ("leftShoulder", "leftHip"), ("rightShoulder", "rightHip"),
                    ("leftHip", "rightHip"),
                    ("leftHip", "leftKnee"), ("leftKnee", "leftAnkle"),
                    ("rightHip", "rightKnee"), ("rightKnee", "rightAnkle")
                ]

                for body in analysis.bodies {
                    for (aKey, bKey) in bonePairs {
                        if let pa = body.joints[aKey], let pb = body.joints[bKey] {
                            var path = Path()
                            path.move(to: toView(pa))
                            path.addLine(to: toView(pb))
                            ctx.stroke(path, with: .color(Color.cyan.opacity(0.85)), lineWidth: 2.0)
                        }
                    }
                    for (_, pt) in body.joints {
                        let vp = toView(pt)
                        let dot = CGRect(x: vp.x - 3.5, y: vp.y - 3.5, width: 7, height: 7)
                        ctx.fill(Path(ellipseIn: dot), with: .color(Color.cyan))
                    }
                    if let waist = body.waistCenter {
                        let vp = toView(waist)
                        let ring = CGRect(x: vp.x - 7, y: vp.y - 7, width: 14, height: 14)
                        ctx.stroke(Path(ellipseIn: ring), with: .color(Color.yellow), lineWidth: 2.0)
                    }
                }

                // Draw detected 76-point face landmarks
                for face in analysis.faces {
                    if face.contour.count >= 3 {
                        var cPath = Path()
                        for (idx, pt) in face.contour.enumerated() {
                            let vp = toView(pt)
                            if idx == 0 { cPath.move(to: vp) } else { cPath.addLine(to: vp) }
                        }
                        ctx.stroke(cPath, with: .color(Color.orange.opacity(0.9)), lineWidth: 1.8)
                    }
                    let featureCenters = [face.leftEyeCenter, face.rightEyeCenter, face.noseCenter, face.mouthCenter].compactMap { $0 }
                    for pt in featureCenters {
                        let vp = toView(pt)
                        let dot = CGRect(x: vp.x - 3, y: vp.y - 3, width: 6, height: 6)
                        ctx.fill(Path(ellipseIn: dot), with: .color(Color.orange))
                    }
                }
            }
        }
    }

    private func liquifyTouchOverlay(image: UIImage) -> some View {
        GeometryReader { geo in
            ZStack {
                Color.clear
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { value in
                                brushCursorPoint = value.location
                            }
                            .onEnded { value in
                                brushCursorPoint = nil
                                applyManualBrushTouch(
                                    start: value.startLocation,
                                    end: value.location,
                                    in: geo.size,
                                    imageSize: image.size
                                )
                            }
                    )

                if let pt = brushCursorPoint {
                    Circle()
                        .stroke(Color.orange, lineWidth: 1.5)
                        .background(Circle().fill(Color.orange.opacity(0.15)))
                        .frame(width: CGFloat(brushSize * 6.5), height: CGFloat(brushSize * 6.5))
                        .position(pt)
                        .allowsHitTesting(false)
                }
            }
        }
    }

    private func applyManualBrushTouch(start: CGPoint, end: CGPoint, in viewSize: CGSize, imageSize: CGSize) {
        guard let tool = activeBrushTool, imageSize.width > 0, imageSize.height > 0 else { return }

        // Compute the fitted image rectangle inside viewSize
        let pad: CGFloat = 8
        let availW = max(1, viewSize.width - pad * 2)
        let availH = max(1, viewSize.height - pad * 2)
        let imgAspect = imageSize.width / imageSize.height
        let viewAspect = availW / availH

        let fitW: CGFloat
        let fitH: CGFloat
        if imgAspect > viewAspect {
            fitW = availW
            fitH = availW / imgAspect
        } else {
            fitH = availH
            fitW = availH * imgAspect
        }
        let originX = (viewSize.width - fitW) * 0.5
        let originY = (viewSize.height - fitH) * 0.5

        let nx = Double((start.x - originX) / fitW)
        let nyTop = Double((start.y - originY) / fitH)
        let ny = 1.0 - nyTop // CIImage origin is bottom-left
        guard nx >= 0, nx <= 1, ny >= 0, ny <= 1 else { return }

        let normRadius = max(0.02, min(0.22, brushSize * 0.011))
        let normStrength = max(0.1, min(1.0, brushStrength / 100.0))

        switch tool {
        case .lock:
            lockedRegions.append(CGPoint(x: nx, y: ny))
        case .unlock:
            lockedRegions.removeAll { hypot(Double($0.x) - nx, Double($0.y) - ny) < normRadius * 1.4 }
        case .restore:
            let beforeCount = settings.liquifyStrokes.count
            let filtered = settings.liquifyStrokes.filter { hypot($0.x - nx, $0.y - ny) > normRadius * 1.4 }
            if filtered.count != beforeCount {
                pushUndoSnapshot()
                settings.liquifyStrokes = filtered
            }
        case .push, .pinch, .bloat:
            // Respect locked regions
            if lockedRegions.contains(where: { hypot(Double($0.x) - nx, Double($0.y) - ny) < normRadius }) {
                return
            }
            pushUndoSnapshot()
            let dx = Double((end.x - start.x) / fitW)
            let dy = -Double((end.y - start.y) / fitH)
            let kind: Int
            switch tool {
            case .push: kind = 0
            case .pinch: kind = 1
            default: kind = 2
            }
            let stroke = LiquifyStroke(
                kind: kind,
                x: nx,
                y: ny,
                dx: max(-0.18, min(0.18, dx)),
                dy: max(-0.18, min(0.18, dy)),
                radius: normRadius,
                strength: normStrength
            )
            settings.reshapeEnabled = true
            settings.liquifyStrokes.append(stroke)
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

                if let tool = activeBrushTool {
                    Button {
                        activeBrushTool = nil
                    } label: {
                        Label("Cọ: \(tool.rawValue) (Tắt)", systemImage: "xmark.circle.fill")
                            .font(.caption2.bold())
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.orange, in: Capsule())
                            .foregroundStyle(Color.black)
                    }
                } else {
                    HStack(spacing: 6) {
                        if !detectedSceneSummary.isEmpty {
                            Label(detectedSceneSummary, systemImage: aiSubjectDetected ? "sparkles" : "sun.max")
                                .font(.caption2.bold())
                                .lineLimit(1)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(Color.green.opacity(0.22), in: Capsule())
                                .foregroundStyle(Color.green)
                        }
                        if lastSubjectAnalysis != nil {
                            Button {
                                showAIOverlay.toggle()
                            } label: {
                                Label(showAIOverlay ? "Ẩn khung AI" : "Khung AI", systemImage: showAIOverlay ? "eye.fill" : "viewfinder")
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(showAIOverlay ? Color.cyan : Color(white: 0.2), in: Capsule())
                                    .foregroundStyle(showAIOverlay ? Color.black : Color.white)
                            }
                        }
                    }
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
        VStack(spacing: 0) {
            colorSubTabBar
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    switch selectedColorSubTab {
                    case .basic: adjustBasicSection
                    case .curve: adjustCurveSection
                    case .regional: adjustRegionalAISection
                    case .detail: adjustDetailSection
                    case .effects: adjustEffectsSection
                    case .crop: adjustCropSection
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 10)
            }
        }
    }

    private var colorSubTabBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ColorSubTab.allCases, id: \.self) { sub in
                    Button {
                        selectedColorSubTab = sub
                    } label: {
                        Text(sub.rawValue)
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                selectedColorSubTab == sub ? Color.orange : Color(white: 0.18),
                                in: Capsule()
                            )
                            .foregroundStyle(selectedColorSubTab == sub ? Color.black : Color.white)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(Color(white: 0.11))
    }

    private var adjustBasicSection: some View {
        VStack(spacing: 11) {
            HStack {
                Button {
                    runAIAutoNormalize()
                } label: {
                    HStack(spacing: 6) {
                        if isRunningAIAuto {
                            ProgressView()
                                .scaleEffect(0.75)
                                .tint(.orange)
                        } else {
                            Image(systemName: "sparkles")
                                .font(.caption)
                                .foregroundStyle(Color.orange)
                        }
                        Text("Tự động chuẩn hoá")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(Color.white)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color(white: 0.14), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(Color.white.opacity(0.65), lineWidth: 1)
                    )
                }
                .disabled(currentOriginal == nil || isRunningAIAuto)

                Spacer()

                Button("Đặt lại bảng chỉnh") {
                    pushUndoSnapshot()
                    resetColorBasicOnly()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.orange)
            }

            HStack {
                Text("Đen trắng")
                    .font(.caption)
                    .foregroundStyle(Color.white)
                Spacer()
                Toggle("", isOn: Binding(
                    get: { settings.isBlackAndWhite },
                    set: { val in
                        pushUndoSnapshot()
                        settings.isBlackAndWhite = val
                    }
                ))
                .labelsHidden()
                .tint(.orange)
            }

            adjustBasicSlidersGroup1
            adjustBasicSlidersGroup2
        }
    }

    private var adjustBasicSlidersGroup1: some View {
        VStack(spacing: 10) {
            intSliderRow("Nhiệt độ", value: $settings.temperature, range: -100...100)
            intSliderRow("Tint", value: $settings.tint, range: -100...100)
            intSliderRow("Phơi sáng", value: Binding(
                get: { settings.exposure * 50.0 },
                set: { settings.exposure = $0 / 50.0 }
            ), range: -100...100)
            intSliderRow("Tương phản", value: Binding(
                get: { (settings.contrast - 1.0) * 200.0 },
                set: { settings.contrast = 1.0 + ($0 / 200.0) }
            ), range: -100...100)
            intSliderRow("Vùng sáng", value: Binding(
                get: { (settings.highlights - 1.0) * 100.0 },
                set: { settings.highlights = max(0.0, min(2.0, 1.0 + ($0 / 100.0))) }
            ), range: -100...100)
            intSliderRow("Vùng tối", value: Binding(
                get: { settings.shadows * 100.0 },
                set: { settings.shadows = $0 / 100.0 }
            ), range: -100...100)
        }
    }

    private var adjustBasicSlidersGroup2: some View {
        VStack(spacing: 10) {
            intSliderRow("Điểm trắng", value: $settings.whites, range: -100...100)
            intSliderRow("Điểm đen", value: $settings.blacks, range: -100...100)
            intSliderRow("Texture", value: $settings.texture, range: -100...100)
            intSliderRow("Clarity", value: $settings.clarity, range: -100...100)
            intSliderRow("Khử mờ", value: $settings.dehaze, range: -100...100)
            intSliderRow("Vibrance", value: Binding(
                get: { settings.vibrance * 100.0 },
                set: { settings.vibrance = $0 / 100.0 }
            ), range: -100...100)
            intSliderRow("Bão hoà", value: Binding(
                get: { (settings.saturation - 1.0) * 100.0 },
                set: { settings.saturation = max(0.0, min(2.0, 1.0 + ($0 / 100.0))) }
            ), range: -100...100)
        }
    }

    private var adjustCurveSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("ĐƯỜNG CONG ÁNH SÁNG")
                    .font(.caption2.bold())
                    .foregroundStyle(Color.secondary)
                Spacer()
                Button("Đặt lại") {
                    pushUndoSnapshot()
                    settings.curveHighlights = 0
                    settings.curveMidtones = 0
                    settings.curveShadows = 0
                }
                .font(.caption2)
                .foregroundStyle(Color.orange)
            }
            intSliderRow("Vùng sáng (High)", value: $settings.curveHighlights, range: -100...100)
            intSliderRow("Trung tính (Mid)", value: $settings.curveMidtones, range: -100...100)
            intSliderRow("Vùng tối (Shadow)", value: $settings.curveShadows, range: -100...100)
        }
    }

    private var adjustRegionalAISection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(aiSubjectDetected
                     ? "AI đã tách Chủ thể & Hậu cảnh độc lập"
                     : "Chọn ảnh có người để AI tách Chủ thể & Nền")
                    .font(.caption2)
                    .foregroundStyle(aiSubjectDetected ? Color.green : Color.secondary)
                Spacer()
                Button("Đặt lại") {
                    pushUndoSnapshot()
                    settings.aiSubjectExposure = 0
                    settings.aiSubjectContrast = 0
                    settings.aiSubjectTemp = 0
                    settings.aiSubjectSat = 0
                    settings.aiBgExposure = 0
                    settings.aiBgContrast = 0
                    settings.aiBgTemp = 0
                    settings.aiBgSat = 0
                }
                .font(.caption2)
                .foregroundStyle(Color.orange)
            }

            HStack(spacing: 0) {
                Button {
                    regionalTargetIsSubject = true
                } label: {
                    Text("Chủ thể (AI)")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(regionalTargetIsSubject ? Color.orange : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(regionalTargetIsSubject ? Color.black : Color.white)
                }
                Button {
                    regionalTargetIsSubject = false
                } label: {
                    Text("Hậu cảnh / Nền (AI)")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(!regionalTargetIsSubject ? Color.orange : Color.clear, in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(!regionalTargetIsSubject ? Color.black : Color.white)
                }
            }
            .background(Color(white: 0.16), in: RoundedRectangle(cornerRadius: 8))

            if regionalTargetIsSubject {
                intSliderRow("Phơi sáng chủ thể", value: $settings.aiSubjectExposure, range: -100...100)
                intSliderRow("Tương phản chủ thể", value: $settings.aiSubjectContrast, range: -100...100)
                intSliderRow("Nhiệt độ chủ thể", value: $settings.aiSubjectTemp, range: -100...100)
                intSliderRow("Bão hoà chủ thể", value: $settings.aiSubjectSat, range: -100...100)
            } else {
                intSliderRow("Phơi sáng nền", value: $settings.aiBgExposure, range: -100...100)
                intSliderRow("Tương phản nền", value: $settings.aiBgContrast, range: -100...100)
                intSliderRow("Nhiệt độ nền", value: $settings.aiBgTemp, range: -100...100)
                intSliderRow("Bão hoà nền", value: $settings.aiBgSat, range: -100...100)
            }
        }
    }

    private var adjustDetailSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            intSliderRow("Tăng độ nét", value: $settings.detailSharpen, range: 0...100)
            intSliderRow("Khử nhiễu (ISO)", value: $settings.detailNoiseReduce, range: 0...100)
        }
    }

    private var adjustEffectsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            intSliderRow("Tối góc (Vignette)", value: $settings.effectVignette, range: -100...100)
            intSliderRow("Hạt phim (Grain)", value: $settings.effectGrain, range: 0...100)
        }
    }

    private var adjustCropSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    pushUndoSnapshot()
                    settings.rotationQuarters = (settings.rotationQuarters + 1) % 4
                } label: {
                    Label("Xoay 90°", systemImage: "rotate.right")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(Color(white: 0.18), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(Color.white)
                }
                Button {
                    pushUndoSnapshot()
                    settings.flipHorizontal.toggle()
                } label: {
                    Label("Lật ngang", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                        .font(.caption.bold())
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 9)
                        .background(settings.flipHorizontal ? Color.orange : Color(white: 0.18), in: RoundedRectangle(cornerRadius: 8))
                        .foregroundStyle(settings.flipHorizontal ? Color.black : Color.white)
                }
            }

            HStack(spacing: 8) {
                cropRatioPill("Gốc", index: 0)
                cropRatioPill("1:1", index: 1)
                cropRatioPill("4:5", index: 2)
                cropRatioPill("3:2", index: 3)
                cropRatioPill("16:9", index: 4)
            }
        }
    }

    private func cropRatioPill(_ title: String, index: Int) -> some View {
        Button {
            pushUndoSnapshot()
            settings.cropAspectIndex = index
        } label: {
            Text(title)
                .font(.caption2.bold())
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .background(settings.cropAspectIndex == index ? Color.orange : Color(white: 0.16), in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(settings.cropAspectIndex == index ? Color.black : Color.white)
        }
    }

    private func runAIAutoNormalize() {
        guard let original = currentOriginal else { return }
        isRunningAIAuto = true
        let currentSettings = settings
        DispatchQueue.global(qos: .userInitiated).async {
            let (autoSettings, sceneSummary) = ImageProcessor.shared.computeAIAutoColor(for: original, baseSettings: currentSettings)
            DispatchQueue.main.async {
                self.pushUndoSnapshot()
                self.settings = autoSettings
                self.detectedSceneSummary = sceneSummary
                self.isRunningAIAuto = false
            }
        }
    }

    private func resetColorBasicOnly() {
        settings.isBlackAndWhite = false
        settings.exposure = 0.0
        settings.contrast = 1.0
        settings.saturation = 1.0
        settings.vibrance = 0.0
        settings.temperature = 0.0
        settings.tint = 0.0
        settings.highlights = 1.0
        settings.shadows = 0.0
        settings.whites = 0.0
        settings.blacks = 0.0
        settings.texture = 0.0
        settings.clarity = 0.0
        settings.dehaze = 0.0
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
            VStack(alignment: .leading, spacing: 12) {
                reshapeHeaderSection
                reshapeBodySlidersGroup1
                reshapeBodySlidersGroup2
                reshapeFaceSlidersGroup1
                reshapeFaceSlidersGroup2
                reshapeManualBrushSection
            }
            .padding()
        }
    }

    private var reshapeHeaderSection: some View {
        HStack(spacing: 10) {
            Image(systemName: "figure.stand")
                .font(.title3)
                .foregroundStyle(Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Nắn dáng")
                    .font(.subheadline.bold())
                    .foregroundStyle(Color.white)
                Text("Kéo thanh để AI tìm người, hoặc dùng cọ nắn tay")
                    .font(.caption2)
                    .foregroundStyle(Color.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { settings.reshapeEnabled },
                set: { val in
                    pushUndoSnapshot()
                    settings.reshapeEnabled = val
                }
            ))
            .labelsHidden()
            .tint(.orange)
        }
    }

    private var reshapeBodySlidersGroup1: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("DÁNG")
                .font(.caption2.bold())
                .foregroundStyle(Color.secondary)
            intSliderRow("Thon gọn cả người", value: $settings.bodySlim, range: -100...100)
            intSliderRow("Vai", value: $settings.bodyShoulder, range: -100...100)
            intSliderRow("Ngực", value: $settings.bodyChest, range: -100...100)
            intSliderRow("Eo", value: $settings.waistSlim, range: -100...100)
            intSliderRow("Hông", value: $settings.bodyHips, range: -100...100)
        }
    }

    private var reshapeBodySlidersGroup2: some View {
        VStack(alignment: .leading, spacing: 10) {
            intSliderRow("Bắp tay", value: $settings.bodyArms, range: -100...100)
            intSliderRow("Đùi", value: $settings.bodyThighs, range: -100...100)
            intSliderRow("Bắp chân", value: $settings.bodyCalves, range: -100...100)
            intSliderRow("Kéo dài chân", value: $settings.legStretch, range: -100...100)
            intSliderRow("Thu nhỏ đầu", value: $settings.headShrink, range: -100...100)
        }
    }

    private var reshapeFaceSlidersGroup1: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("MẶT")
                .font(.caption2.bold())
                .foregroundStyle(Color.secondary)
                .padding(.top, 4)
            intSliderRow("Thon mặt", value: $settings.faceSlim, range: -100...100)
            intSliderRow("Hàm", value: $settings.faceJaw, range: -100...100)
            intSliderRow("Cằm", value: $settings.faceChin, range: -100...100)
            intSliderRow("Trán", value: $settings.faceForehead, range: -100...100)
        }
    }

    private var reshapeFaceSlidersGroup2: some View {
        VStack(alignment: .leading, spacing: 10) {
            intSliderRow("Mắt to", value: $settings.faceBigEyes, range: -100...100)
            intSliderRow("Thon mũi", value: $settings.faceSlimNose, range: -100...100)
            intSliderRow("Miệng", value: $settings.faceMouth, range: -100...100)
            intSliderRow("Nụ cười", value: $settings.faceSmile, range: -100...100)
            intSliderRow("Giữ nền", value: $settings.reshapePreserveBg, range: 0...100)
        }
    }

    private var reshapeManualBrushSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("CỌ NẮN TAY")
                .font(.caption2.bold())
                .foregroundStyle(Color.secondary)
                .padding(.top, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(ManualBrushTool.allCases, id: \.self) { tool in
                        Button {
                            if activeBrushTool == tool {
                                activeBrushTool = nil
                            } else {
                                activeBrushTool = tool
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: tool.iconName)
                                    .font(.caption2)
                                Text(tool.rawValue)
                                    .font(.caption.weight(.medium))
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                activeBrushTool == tool ? Color.orange : Color(white: 0.14),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(activeBrushTool == tool ? Color.orange : Color.white.opacity(0.45), lineWidth: 1)
                            )
                            .foregroundStyle(activeBrushTool == tool ? Color.black : Color.white)
                        }
                    }
                }
            }

            HStack(spacing: 10) {
                Text("Cỡ cọ")
                    .font(.caption)
                    .frame(width: 115, alignment: .leading)
                Slider(value: $brushSize, in: 1.0...20.0, step: 0.5)
                    .tint(.orange)
                Text(String(format: "%.1f", brushSize))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.secondary)
                    .frame(width: 38, alignment: .trailing)
            }

            intSliderRow("Lực", value: $brushStrength, range: 0...100)

            HStack(spacing: 16) {
                Button("Bỏ nét cọ") {
                    if !settings.liquifyStrokes.isEmpty {
                        pushUndoSnapshot()
                        settings.liquifyStrokes.removeAll()
                    }
                    lockedRegions.removeAll()
                }
                .font(.footnote)
                .foregroundStyle(settings.liquifyStrokes.isEmpty ? Color.secondary : Color.white)
                .disabled(settings.liquifyStrokes.isEmpty && lockedRegions.isEmpty)

                Button("Đặt lại nắn dáng") {
                    pushUndoSnapshot()
                    resetReshapeOnly()
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Color.orange)

                Spacer()
            }
            .padding(.top, 4)
        }
    }

    private func resetReshapeOnly() {
        settings.legStretch = 0
        settings.legLinePosition = 0.58
        settings.bodySlim = 0
        settings.bodyShoulder = 0
        settings.bodyChest = 0
        settings.waistSlim = 0
        settings.waistPosition = 0.48
        settings.bodyHips = 0
        settings.bodyArms = 0
        settings.bodyThighs = 0
        settings.bodyCalves = 0
        settings.headShrink = 0
        settings.faceSlim = 0
        settings.faceJaw = 0
        settings.faceChin = 0
        settings.faceForehead = 0
        settings.faceBigEyes = 0
        settings.faceSlimNose = 0
        settings.faceMouth = 0
        settings.faceSmile = 0
        settings.reshapePreserveBg = 40
        settings.liquifyStrokes.removeAll()
        lockedRegions.removeAll()
        activeBrushTool = nil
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
        refreshPreview()
        prewarmCurrentPhotoAI()

        if tetherManager.autoSaveToPhotos {
            let appliedSettings = tetherManager.autoApplyPreset ? settings : .default
            let appliedLUT = tetherManager.autoApplyPreset ? activeLUT : nil
            DispatchQueue.global(qos: .userInitiated).async {
                let (rendered, _) = ImageProcessor.shared.render(image: image, settings: appliedSettings, lut: appliedLUT)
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
                prewarmCurrentPhotoAI()
            }
        }
    }

    private func prewarmCurrentPhotoAI() {
        guard let original = currentOriginal else { return }
        RealtimeRenderCoordinator.shared.prewarmAI(for: original) { subject in
            guard self.currentOriginal === original else { return }
            self.aiSubjectDetected = subject.hasPerson
            self.aiFaceDetected = subject.hasFace
            self.lastSubjectAnalysis = subject
            self.detectedSceneSummary = subject.sceneSummary
            self.aiEngineBadge = subject.aiEngineLabel
            if self.settings.hasAnyRegionalAIAdjustment || self.settings.hasAnySkinAdjustment || self.settings.hasAnyReshapeAdjustment {
                self.refreshPreview()
            }
        }
    }

    private func refreshPreview() {
        guard let original = currentOriginal else {
            previewImage = nil
            aiSubjectDetected = false
            aiFaceDetected = false
            lastSubjectAnalysis = nil
            detectedSceneSummary = ""
            return
        }
        let currentSettings = settings
        let currentLUT = activeLUT
        RealtimeRenderCoordinator.shared.schedulePreviewRender(
            original: original,
            settings: currentSettings,
            lut: currentLUT
        ) { rendered, subject in
            guard self.currentOriginal === original else { return }
            self.previewImage = rendered
            if subject.imageExtent != .zero {
                self.aiSubjectDetected = subject.hasPerson
                self.aiFaceDetected = subject.hasFace
                self.lastSubjectAnalysis = subject
                self.detectedSceneSummary = subject.sceneSummary
                self.aiEngineBadge = subject.aiEngineLabel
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
