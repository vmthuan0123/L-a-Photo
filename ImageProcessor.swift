import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
import Metal
import UIKit
import Vision

struct DetectedFaceInfo {
    let rect: CGRect                  // CIImage pixel coordinates (origin bottom-left, normalized 0,0 extent)
    let rollAngle: CGFloat            // radians
    let contour: [CGPoint]
    let leftEye: [CGPoint]
    let rightEye: [CGPoint]
    let leftEyebrow: [CGPoint]
    let rightEyebrow: [CGPoint]
    let nose: [CGPoint]
    let noseCrest: [CGPoint]
    let outerLips: [CGPoint]

    var leftEyeCenter: CGPoint? { Self.centroid(leftEye) }
    var rightEyeCenter: CGPoint? { Self.centroid(rightEye) }
    var noseCenter: CGPoint? { Self.centroid(nose) ?? Self.centroid(noseCrest) }
    var mouthCenter: CGPoint? { Self.centroid(outerLips) }

    var mouthLeftCorner: CGPoint? { outerLips.min(by: { $0.x < $1.x }) }
    var mouthRightCorner: CGPoint? { outerLips.max(by: { $0.x < $1.x }) }

    var eyeDistance: CGFloat {
        if let l = leftEyeCenter, let r = rightEyeCenter {
            return hypot(r.x - l.x, r.y - l.y)
        }
        return rect.width * 0.42
    }

    static func centroid(_ pts: [CGPoint]) -> CGPoint? {
        guard !pts.isEmpty else { return nil }
        var sx: CGFloat = 0
        var sy: CGFloat = 0
        for p in pts {
            sx += p.x
            sy += p.y
        }
        let n = CGFloat(pts.count)
        return CGPoint(x: sx / n, y: sy / n)
    }
}

struct DetectedBodyPose {
    let joints: [String: CGPoint]     // CIImage pixel coordinates (origin bottom-left)
    let confidences: [String: Float]

    var shoulderWidth: CGFloat? {
        guard let l = joints["leftShoulder"], let r = joints["rightShoulder"] else { return nil }
        let d = hypot(r.x - l.x, r.y - l.y)
        return d > 12 ? d : nil
    }

    var hipWidth: CGFloat? {
        guard let l = joints["leftHip"], let r = joints["rightHip"] else { return nil }
        let d = hypot(r.x - l.x, r.y - l.y)
        return d > 10 ? d : nil
    }

    var midShoulder: CGPoint? {
        if let l = joints["leftShoulder"], let r = joints["rightShoulder"] {
            return CGPoint(x: (l.x + r.x) * 0.5, y: (l.y + r.y) * 0.5)
        }
        return joints["neck"]
    }

    var midHip: CGPoint? {
        if let l = joints["leftHip"], let r = joints["rightHip"] {
            return CGPoint(x: (l.x + r.x) * 0.5, y: (l.y + r.y) * 0.5)
        }
        return joints["root"]
    }

    var torsoHeight: CGFloat? {
        guard let top = midShoulder, let bot = midHip else { return nil }
        let d = hypot(top.x - bot.x, top.y - bot.y)
        return d > 16 ? d : nil
    }

    var torsoAngle: CGFloat {
        if let top = midShoulder, let bot = midHip {
            return atan2(top.y - bot.y, top.x - bot.x)
        }
        return .pi / 2.0
    }

    var waistCenter: CGPoint? {
        guard let top = midShoulder, let bot = midHip else { return nil }
        return CGPoint(
            x: bot.x + (top.x - bot.x) * 0.42,
            y: bot.y + (top.y - bot.y) * 0.42
        )
    }

    var chestCenter: CGPoint? {
        guard let top = midShoulder, let bot = midHip else { return nil }
        return CGPoint(
            x: top.x + (bot.x - top.x) * 0.28,
            y: top.y + (bot.y - top.y) * 0.28
        )
    }

    var verticalSpan: CGFloat {
        let ys = joints.values.map { $0.y }
        guard let minY = ys.min(), let maxY = ys.max() else { return 0 }
        return maxY - minY
    }
}

enum AISceneCategory: String {
    case backlit = "Ngược sáng"
    case outdoorFoliage = "Ngoài trời • Cây xanh"
    case goldenHour = "Hoàng hôn / Nắng ấm"
    case outdoorBright = "Ngoài trời • Nắng gắt"
    case outdoorSoft = "Ngoài trời • Dịu nhẹ"
    case indoorWarm = "Trong nhà • Đèn ấm"
    case indoorNeutral = "Trong nhà"
    case nightLowLight = "Đêm / Thiếu sáng"
    case studioClean = "Studio / Phông sáng"
    case balanced = "Ánh sáng tự nhiên"
}

struct SubjectAnalysisResult {
    let imageExtent: CGRect
    let hasPerson: Bool
    let hasFace: Bool
    let personMask: CIImage?
    let coreMLFaceSkinMask: CIImage?
    let faceFeatureExclusionMask: CIImage?
    let adaptiveSkinCubeData: Data?
    let faces: [DetectedFaceInfo]
    let bodies: [DetectedBodyPose]
    let sceneCategory: AISceneCategory
    let sceneSummary: String
    let aiEngineLabel: String

    var faceRect: CGRect? { faces.first?.rect }
    var joints: [String: CGPoint] { bodies.first?.joints ?? [:] }

    static let empty = SubjectAnalysisResult(
        imageExtent: .zero,
        hasPerson: false,
        hasFace: false,
        personMask: nil,
        coreMLFaceSkinMask: nil,
        faceFeatureExclusionMask: nil,
        adaptiveSkinCubeData: nil,
        faces: [],
        bodies: [],
        sceneCategory: .balanced,
        sceneSummary: "Ánh sáng tự nhiên",
        aiEngineLabel: "Apple Vision AI"
    )
}

final class ImageProcessor {
    static let shared = ImageProcessor()
    private let context: CIContext
    private let defaultSkinCubeData: Data
    private let skinCubeDim: Int = 16

    // Cache AI analysis per image instance so real-time slider dragging never re-runs Vision/CoreML
    private var cachedMaskKey: ObjectIdentifier?
    private var cachedAnalysis: SubjectAnalysisResult?
    private let cacheLock = NSLock()

    private init() {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB) as Any,
            .cacheIntermediates: false
        ]
        if let device = MTLCreateSystemDefaultDevice() {
            self.context = CIContext(mtlDevice: device, options: options)
        } else {
            self.context = CIContext(options: options)
        }
        self.defaultSkinCubeData = ImageProcessor.buildSkinToneMaskCube(
            dimension: 16,
            centerCb: 105.0,
            centerCr: 152.0,
            cbRadius: 23.0,
            crRadius: 23.0,
            minY: 34.0
        )
    }

    // MARK: - Fast Real-Time Preview Proxy Generator (1280px upright UIImage)

    func makePreviewProxy(from image: UIImage, maxSide: CGFloat = 1280.0) -> UIImage {
        guard let oriented = normalizedCIImage(from: image) else { return image }
        let ext = oriented.extent
        let longest = max(ext.width, ext.height)
        guard longest > maxSide else {
            if let cg = context.createCGImage(oriented, from: ext) {
                return UIImage(cgImage: cg)
            }
            return image
        }
        let scale = maxSide / longest
        let scaled = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cg = context.createCGImage(scaled, from: scaled.extent) else { return image }
        return UIImage(cgImage: cg)
    }

    // MARK: - Normalized Zero-Origin CIImage

    private func normalizedCIImage(from image: UIImage) -> CIImage? {
        guard let baseCI = CIImage(image: image) else { return nil }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: image.imageOrientation))
        let ext = oriented.extent
        if abs(ext.origin.x) > 0.01 || abs(ext.origin.y) > 0.01 {
            return oriented.transformed(by: CGAffineTransform(translationX: -ext.origin.x, y: -ext.origin.y))
        }
        return oriented
    }

    // MARK: - Adaptive & Default Skin-Tone 3D LUT Mask

    private static func buildSkinToneMaskCube(
        dimension: Int,
        centerCb: Float,
        centerCr: Float,
        cbRadius: Float,
        crRadius: Float,
        minY: Float
    ) -> Data {
        var values: [Float] = []
        values.reserveCapacity(dimension * dimension * dimension * 4)

        for bIdx in 0..<dimension {
            let b = Float(bIdx) / Float(dimension - 1)
            for gIdx in 0..<dimension {
                let g = Float(gIdx) / Float(dimension - 1)
                for rIdx in 0..<dimension {
                    let r = Float(rIdx) / Float(dimension - 1)

                    let r255 = r * 255.0
                    let g255 = g * 255.0
                    let b255 = b * 255.0
                    let y  =  0.299 * r255 + 0.587 * g255 + 0.114 * b255
                    let cb = 128.0 - 0.168736 * r255 - 0.331264 * g255 + 0.5 * b255
                    let cr = 128.0 + 0.5 * r255 - 0.418688 * g255 - 0.081312 * b255

                    let dCb = (cb - centerCb) / max(8.0, cbRadius)
                    let dCr = (cr - centerCr) / max(8.0, crRadius)
                    let dist = sqrt(dCb * dCb + dCr * dCr)
                    let chromaScore: Float
                    if dist <= 0.72 {
                        chromaScore = 1.0
                    } else if dist >= 1.32 {
                        chromaScore = 0.0
                    } else {
                        let t = (dist - 0.72) / 0.60
                        chromaScore = 1.0 - t * t * (3.0 - 2.0 * t)
                    }

                    let yScore = smoothRange(y, low: minY, high: 248.0, edge: 18.0)
                    let warmScore: Float = (r255 >= g255 - 10.0 && r255 >= b255 - 6.0) ? 1.0 : 0.0

                    let maskVal = max(0.0, min(1.0, chromaScore * yScore * warmScore))
                    values.append(maskVal)
                    values.append(maskVal)
                    values.append(maskVal)
                    values.append(1.0)
                }
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }

    private static func smoothRange(_ x: Float, low: Float, high: Float, edge: Float) -> Float {
        if x < low - edge || x > high + edge { return 0.0 }
        if x >= low && x <= high { return 1.0 }
        if x < low { return (x - (low - edge)) / edge }
        return ((high + edge) - x) / edge
    }

    // MARK: - Cached Subject Analysis

    func cachedSubjectAnalysis(for image: UIImage) -> SubjectAnalysisResult? {
        let key = ObjectIdentifier(image)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if cachedMaskKey == key {
            return cachedAnalysis
        }
        return nil
    }

    func analyzeSubject(for image: UIImage) -> SubjectAnalysisResult {
        let key = ObjectIdentifier(image)
        cacheLock.lock()
        if cachedMaskKey == key, let existing = cachedAnalysis {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        guard let oriented = normalizedCIImage(from: image) else {
            return .empty
        }
        let ext = oriented.extent
        guard ext.width > 8, ext.height > 8 else { return .empty }

        let analysisMaxSide: CGFloat = 1280.0
        let analysisScale = max(ext.width, ext.height) > analysisMaxSide
            ? (analysisMaxSide / max(ext.width, ext.height))
            : 1.0
        let analysisCI = analysisScale < 0.999
            ? oriented.transformed(by: CGAffineTransform(scaleX: analysisScale, y: analysisScale))
            : oriented

        guard let analysisCG = context.createCGImage(analysisCI, from: analysisCI.extent) else {
            return .empty
        }

        let segRequest = VNGeneratePersonSegmentationRequest()
        segRequest.qualityLevel = .accurate
        segRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8

        let faceRequest = VNDetectFaceLandmarksRequest()
        faceRequest.revision = VNDetectFaceLandmarksRequestRevision3
        faceRequest.constellation = .constellation76Points

        let poseRequest = VNDetectHumanBodyPoseRequest()
        let classifyRequest = VNClassifyImageRequest()

        let handler = VNImageRequestHandler(cgImage: analysisCG, orientation: .up, options: [:])
        do {
            try handler.perform([segRequest, faceRequest, poseRequest, classifyRequest])
        } catch {
            do {
                try handler.perform([segRequest, faceRequest, poseRequest])
            } catch {
                return .empty
            }
        }

        // --- A. Person Segmentation Mask ---
        var scaledMask: CIImage? = nil
        var hasPerson = false
        if let obs = segRequest.results?.first {
            let rawMask = CIImage(cvPixelBuffer: obs.pixelBuffer)
            let areaMax = CIFilter(
                name: "CIAreaMaximum",
                parameters: [
                    kCIInputImageKey: rawMask,
                    kCIInputExtentKey: CIVector(cgRect: rawMask.extent)
                ]
            )
            if let maxImg = areaMax?.outputImage {
                var pixel: [UInt8] = [0, 0, 0, 0]
                context.render(
                    maxImg,
                    toBitmap: &pixel,
                    rowBytes: 4,
                    bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                    format: .RGBA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB()
                )
                if pixel[0] > 45 {
                    hasPerson = true
                    let sx = ext.width / rawMask.extent.width
                    let sy = ext.height / rawMask.extent.height
                    scaledMask = rawMask
                        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                        .cropped(to: ext)
                }
            }
        }

        // --- B. 76-Point Face Landmarks ---
        var faces: [DetectedFaceInfo] = []
        if let faceResults = faceRequest.results {
            let sortedFaces = faceResults.sorted {
                ($0.boundingBox.width * $0.boundingBox.height) > ($1.boundingBox.width * $1.boundingBox.height)
            }
            for faceObs in sortedFaces {
                let bb = faceObs.boundingBox
                guard bb.width > 0.025, bb.height > 0.025 else { continue }
                let rect = CGRect(
                    x: bb.origin.x * ext.width,
                    y: bb.origin.y * ext.height,
                    width: bb.size.width * ext.width,
                    height: bb.size.height * ext.height
                )

                func convertPoints(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
                    guard let pts = region?.normalizedPoints, !pts.isEmpty else { return [] }
                    return pts.map { p in
                        CGPoint(
                            x: rect.minX + p.x * rect.width,
                            y: rect.minY + p.y * rect.height
                        )
                    }
                }

                let leftEyePts = convertPoints(faceObs.landmarks?.leftEye)
                let rightEyePts = convertPoints(faceObs.landmarks?.rightEye)
                var roll: CGFloat = CGFloat(faceObs.roll?.doubleValue ?? 0.0)
                if let le = DetectedFaceInfo.centroid(leftEyePts),
                   let re = DetectedFaceInfo.centroid(rightEyePts) {
                    roll = atan2(re.y - le.y, re.x - le.x)
                }

                faces.append(DetectedFaceInfo(
                    rect: rect,
                    rollAngle: roll,
                    contour: convertPoints(faceObs.landmarks?.faceContour),
                    leftEye: leftEyePts,
                    rightEye: rightEyePts,
                    leftEyebrow: convertPoints(faceObs.landmarks?.leftEyebrow),
                    rightEyebrow: convertPoints(faceObs.landmarks?.rightEyebrow),
                    nose: convertPoints(faceObs.landmarks?.nose),
                    noseCrest: convertPoints(faceObs.landmarks?.noseCrest),
                    outerLips: convertPoints(faceObs.landmarks?.outerLips)
                ))
            }
        }

        // --- C. Multi-Person Body Pose ---
        var bodies: [DetectedBodyPose] = []
        if let poseResults = poseRequest.results {
            let mapKeys: [(VNHumanBodyPoseObservation.JointName, String)] = [
                (.nose, "nose"),
                (.neck, "neck"),
                (.leftShoulder, "leftShoulder"),
                (.rightShoulder, "rightShoulder"),
                (.leftElbow, "leftElbow"),
                (.rightElbow, "rightElbow"),
                (.leftWrist, "leftWrist"),
                (.rightWrist, "rightWrist"),
                (.root, "root"),
                (.leftHip, "leftHip"),
                (.rightHip, "rightHip"),
                (.leftKnee, "leftKnee"),
                (.rightKnee, "rightKnee"),
                (.leftAnkle, "leftAnkle"),
                (.rightAnkle, "rightAnkle")
            ]

            for poseObs in poseResults {
                guard let allPts = try? poseObs.recognizedPoints(.all) else { continue }
                var joints: [String: CGPoint] = [:]
                var confs: [String: Float] = [:]
                for (jointKey, name) in mapKeys {
                    if let p = allPts[jointKey], p.confidence >= 0.30 {
                        let px = p.location.x * ext.width
                        let py = p.location.y * ext.height
                        if px >= 0, px <= ext.width, py >= 0, py <= ext.height {
                            joints[name] = CGPoint(x: px, y: py)
                            confs[name] = p.confidence
                        }
                    }
                }
                if joints.count >= 3 {
                    bodies.append(DetectedBodyPose(joints: joints, confidences: confs))
                }
            }
            bodies.sort { $0.verticalSpan > $1.verticalSpan }
        }

        // --- C2. Open-Source Core ML Models (RMBG-1.4 Portrait Matte + BiSeNet FaceParsing) ---
        let anySubjectDetected = hasPerson || !faces.isEmpty || !bodies.isEmpty
        if anySubjectDetected,
           let rmbgMask = CoreMLModelManager.shared.predictSubjectMatte(from: analysisCG, fullExtent: ext) {
            scaledMask = rmbgMask
            hasPerson = true
        }
        let coreMLFaceSkin = !faces.isEmpty
            ? CoreMLModelManager.shared.predictFaceSkinMask(from: analysisCG, faces: faces, fullExtent: ext)
            : nil

        // --- D. Face Feature Protection Mask ---
        let featureExclusionMask = buildFaceFeatureExclusionMask(faces: faces, extent: ext)

        // --- E. Photo-Calibrated Adaptive Skin LUT ---
        let adaptiveSkinCube = buildAdaptiveSkinCube(orientedImage: oriented, faces: faces)

        // --- F. Scene & Environment Classification ---
        let sceneTags = (classifyRequest.results ?? [])
            .filter { $0.confidence >= 0.12 }
            .prefix(25)
            .map { ($0.identifier.lowercased(), Double($0.confidence)) }
        let (sceneCat, sceneText) = classifySceneAndLighting(
            oriented: oriented,
            personMask: scaledMask,
            sceneTags: sceneTags,
            personCount: max(faces.count, bodies.count, hasPerson ? 1 : 0)
        )

        let result = SubjectAnalysisResult(
            imageExtent: ext,
            hasPerson: anySubjectDetected,
            hasFace: !faces.isEmpty,
            personMask: scaledMask,
            coreMLFaceSkinMask: coreMLFaceSkin,
            faceFeatureExclusionMask: featureExclusionMask,
            adaptiveSkinCubeData: adaptiveSkinCube,
            faces: faces,
            bodies: bodies,
            sceneCategory: sceneCat,
            sceneSummary: sceneText,
            aiEngineLabel: CoreMLModelManager.shared.activeEngineLabel
        )

        cacheLock.lock()
        cachedMaskKey = key
        cachedAnalysis = result
        cacheLock.unlock()
        return result
    }

    private func buildFaceFeatureExclusionMask(faces: [DetectedFaceInfo], extent: CGRect) -> CIImage? {
        guard !faces.isEmpty, extent.width > 8, extent.height > 8 else { return nil }
        let maxSide: CGFloat = 512.0
        let scale = min(1.0, maxSide / max(extent.width, extent.height))
        let w = max(16, Int((extent.width * scale).rounded()))
        let h = max(16, Int((extent.height * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceGray()
        guard let cgCtx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.none.rawValue
        ) else { return nil }

        cgCtx.setFillColor(gray: 1.0, alpha: 1.0)
        cgCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        cgCtx.setFillColor(gray: 0.0, alpha: 1.0)
        cgCtx.setStrokeColor(gray: 0.0, alpha: 1.0)

        func fillPolygon(_ pts: [CGPoint], padScale: CGFloat) {
            guard pts.count >= 3, let center = DetectedFaceInfo.centroid(pts) else { return }
            cgCtx.beginPath()
            for (idx, p) in pts.enumerated() {
                let ex = (center.x + (p.x - center.x) * padScale) * scale
                let ey = (center.y + (p.y - center.y) * padScale) * scale
                if idx == 0 {
                    cgCtx.move(to: CGPoint(x: ex, y: ey))
                } else {
                    cgCtx.addLine(to: CGPoint(x: ex, y: ey))
                }
            }
            cgCtx.closePath()
            cgCtx.fillPath()
        }

        func strokeBand(_ pts: [CGPoint], width: CGFloat) {
            guard pts.count >= 2 else { return }
            cgCtx.setLineWidth(max(2.0, width * scale))
            cgCtx.setLineCap(.round)
            cgCtx.setLineJoin(.round)
            cgCtx.beginPath()
            for (idx, p) in pts.enumerated() {
                let px = p.x * scale
                let py = p.y * scale
                if idx == 0 {
                    cgCtx.move(to: CGPoint(x: px, y: py))
                } else {
                    cgCtx.addLine(to: CGPoint(x: px, y: py))
                }
            }
            cgCtx.strokePath()
        }

        for face in faces {
            fillPolygon(face.leftEye, padScale: 1.45)
            fillPolygon(face.rightEye, padScale: 1.45)
            fillPolygon(face.outerLips, padScale: 1.20)
            strokeBand(face.leftEyebrow, width: face.rect.height * 0.075)
            strokeBand(face.rightEyebrow, width: face.rect.height * 0.075)
        }

        guard let maskCG = cgCtx.makeImage() else { return nil }
        let maskCI = CIImage(cgImage: maskCG)
            .transformed(by: CGAffineTransform(
                scaleX: extent.width / CGFloat(w),
                y: extent.height / CGFloat(h)
            ))
            .cropped(to: extent)

        let blur = CIFilter.gaussianBlur()
        blur.inputImage = maskCI.clampedToExtent()
        blur.radius = Float(max(1.5, min(extent.width, extent.height) * 0.0035))
        return blur.outputImage?.cropped(to: extent) ?? maskCI
    }

    private func buildAdaptiveSkinCube(orientedImage: CIImage, faces: [DetectedFaceInfo]) -> Data? {
        guard let primary = faces.first else { return nil }
        let fr = primary.rect
        let ext = orientedImage.extent

        let sampleRects: [CGRect] = [
            CGRect(x: fr.minX + fr.width * 0.18, y: fr.minY + fr.height * 0.36, width: fr.width * 0.18, height: fr.height * 0.16),
            CGRect(x: fr.minX + fr.width * 0.64, y: fr.minY + fr.height * 0.36, width: fr.width * 0.18, height: fr.height * 0.16),
            CGRect(x: fr.minX + fr.width * 0.34, y: fr.minY + fr.height * 0.72, width: fr.width * 0.32, height: fr.height * 0.14)
        ]

        var cbSamples: [Float] = []
        var crSamples: [Float] = []
        for rawR in sampleRects {
            let clipped = rawR.intersection(ext)
            guard clipped.width >= 4, clipped.height >= 4 else { continue }
            if let avgF = CIFilter(name: "CIAreaAverage", parameters: [
                kCIInputImageKey: orientedImage,
                kCIInputExtentKey: CIVector(cgRect: clipped)
            ]), let avgOut = avgF.outputImage {
                var px: [UInt8] = [0, 0, 0, 255]
                context.render(
                    avgOut,
                    toBitmap: &px,
                    rowBytes: 4,
                    bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                    format: .RGBA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB()
                )
                let r = Float(px[0])
                let g = Float(px[1])
                let b = Float(px[2])
                let cb = 128.0 - 0.168736 * r - 0.331264 * g + 0.5 * b
                let cr = 128.0 + 0.5 * r - 0.418688 * g - 0.081312 * b
                if cb >= 68 && cb <= 136 && cr >= 124 && cr <= 186 {
                    cbSamples.append(cb)
                    crSamples.append(cr)
                }
            }
        }

        guard !cbSamples.isEmpty else { return nil }
        let meanCb = cbSamples.reduce(0, +) / Float(cbSamples.count)
        let meanCr = crSamples.reduce(0, +) / Float(crSamples.count)

        return ImageProcessor.buildSkinToneMaskCube(
            dimension: skinCubeDim,
            centerCb: meanCb,
            centerCr: meanCr,
            cbRadius: 19.0,
            crRadius: 19.0,
            minY: 32.0
        )
    }

    // MARK: - Scene & Lighting Classification

    private func classifySceneAndLighting(
        oriented: CIImage,
        personMask: CIImage?,
        sceneTags: [(String, Double)],
        personCount: Int
    ) -> (AISceneCategory, String) {
        let ext = oriented.extent
        let scale = max(ext.width, ext.height) > 384 ? (384.0 / max(ext.width, ext.height)) : 1.0
        let small = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let sExt = small.extent

        let (avgR, avgG, avgB) = measureAverageRGB(in: small, extent: sExt)
        let overallLuma = 0.299 * avgR + 0.587 * avgG + 0.114 * avgB

        var subLuma = overallLuma
        var bgLuma = overallLuma
        if let mask = personMask {
            let smallMask = mask.transformed(by: CGAffineTransform(scaleX: scale, y: scale)).cropped(to: sExt)
            if let sRGB = measureMaskedAverageRGB(image: small, mask: smallMask, extent: sExt) {
                subLuma = 0.299 * sRGB.0 + 0.587 * sRGB.1 + 0.114 * sRGB.2
            }
            let inv = CIFilter.colorInvert()
            inv.inputImage = smallMask
            if let bgMask = inv.outputImage?.cropped(to: sExt),
               let bRGB = measureMaskedAverageRGB(image: small, mask: bgMask, extent: sExt) {
                bgLuma = 0.299 * bRGB.0 + 0.587 * bRGB.1 + 0.114 * bRGB.2
            }
        }

        func tagScore(_ keywords: [String]) -> Double {
            var best = 0.0
            for (tag, conf) in sceneTags {
                for kw in keywords {
                    if tag.contains(kw) {
                        best = max(best, conf)
                    }
                }
            }
            return best
        }

        let foliageScore = tagScore(["foliage", "plant", "tree", "forest", "grass", "park", "garden", "leaf", "nature", "woods"])
        let sunsetScore  = tagScore(["sunset", "sunrise", "dusk", "golden", "twilight", "dawn"])
        let outdoorScore = tagScore(["outdoor", "sky", "cloud", "beach", "ocean", "mountain", "street", "road", "field", "landscape"])
        let indoorScore  = tagScore(["indoor", "room", "interior", "home", "restaurant", "cafe", "office", "hall", "bedroom", "living"])
        let nightScore   = tagScore(["night", "dark", "stage", "concert", "neon", "firework", "evening"])
        let studioScore  = tagScore(["studio", "backdrop", "white_background"])

        let category: AISceneCategory
        if personMask != nil && (bgLuma - subLuma) > 0.13 && bgLuma > 0.45 {
            category = .backlit
        } else if nightScore > 0.28 || overallLuma < 0.23 {
            category = .nightLowLight
        } else if sunsetScore > 0.25 || ((avgR - avgB) > 0.14 && outdoorScore > 0.20) {
            category = .goldenHour
        } else if foliageScore > 0.25 || (avgG > avgR * 1.04 && avgG > avgB * 1.08 && outdoorScore > 0.15) {
            category = .outdoorFoliage
        } else if studioScore > 0.25 || (bgLuma > 0.78 && indoorScore > 0.15) {
            category = .studioClean
        } else if indoorScore > 0.25 && outdoorScore < 0.20 {
            category = (avgR - avgB) > 0.08 ? .indoorWarm : .indoorNeutral
        } else if outdoorScore > 0.22 {
            category = overallLuma > 0.62 ? .outdoorBright : .outdoorSoft
        } else if (avgR - avgB) > 0.11 && overallLuma < 0.52 {
            category = .indoorWarm
        } else {
            category = .balanced
        }

        let personSuffix: String
        if personCount == 1 {
            personSuffix = " • 1 chủ thể"
        } else if personCount > 1 {
            personSuffix = " • \(personCount) người"
        } else {
            personSuffix = ""
        }
        return (category, "\(category.rawValue)\(personSuffix)")
    }

    private func measureAverageRGB(in image: CIImage, extent: CGRect) -> (Double, Double, Double) {
        var px: [UInt8] = [128, 128, 128, 255]
        if let f = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: image,
            kCIInputExtentKey: CIVector(cgRect: extent)
        ]), let out = f.outputImage {
            context.render(
                out,
                toBitmap: &px,
                rowBytes: 4,
                bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }
        return (Double(px[0]) / 255.0, Double(px[1]) / 255.0, Double(px[2]) / 255.0)
    }

    private func measureMaskedAverageRGB(image: CIImage, mask: CIImage, extent: CGRect) -> (Double, Double, Double)? {
        let mult = CIFilter.multiplyCompositing()
        mult.inputImage = image
        mult.backgroundImage = mask
        guard let masked = mult.outputImage?.cropped(to: extent) else { return nil }
        let (mr, mg, mb) = measureAverageRGB(in: masked, extent: extent)
        let (cov, _, _) = measureAverageRGB(in: mask, extent: extent)
        guard cov > 0.03 else { return nil }
        return (min(1.0, mr / cov), min(1.0, mg / cov), min(1.0, mb / cov))
    }

    // MARK: - AI Tự động chuẩn hóa

    func computeAIAutoColor(for image: UIImage, baseSettings: ColorSettings) -> (ColorSettings, String) {
        guard let oriented = normalizedCIImage(from: image) else {
            return (baseSettings, "Chưa phân tích được ảnh")
        }
        let extent = oriented.extent
        let subject = analyzeSubject(for: image)

        let maxSide = max(extent.width, extent.height)
        let scale = maxSide > 512 ? (512.0 / maxSide) : 1.0
        let small = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let smallExtent = small.extent

        let (avgR, avgG, avgB) = measureAverageRGB(in: small, extent: smallExtent)
        let overallLuma = 0.299 * avgR + 0.587 * avgG + 0.114 * avgB

        var subLuma = overallLuma
        var bgLuma = overallLuma
        if let personMask = subject.personMask {
            let smallMask = personMask.transformed(by: CGAffineTransform(scaleX: scale, y: scale)).cropped(to: smallExtent)
            if let sRGB = measureMaskedAverageRGB(image: small, mask: smallMask, extent: smallExtent) {
                subLuma = 0.299 * sRGB.0 + 0.587 * sRGB.1 + 0.114 * sRGB.2
            }
            let inv = CIFilter.colorInvert()
            inv.inputImage = smallMask
            if let bgMask = inv.outputImage?.cropped(to: smallExtent),
               let bRGB = measureMaskedAverageRGB(image: small, mask: bgMask, extent: smallExtent) {
                bgLuma = 0.299 * bRGB.0 + 0.587 * bRGB.1 + 0.114 * bRGB.2
            }
        }

        var faceLuma: Double? = nil
        var faceRGB: (Double, Double, Double)? = nil
        if let fr = subject.faces.first?.rect {
            let scaledFR = CGRect(
                x: fr.minX * scale,
                y: fr.minY * scale,
                width: fr.width * scale,
                height: fr.height * scale
            ).intersection(smallExtent)
            if scaledFR.width >= 6, scaledFR.height >= 6 {
                let rgb = measureAverageRGB(in: small, extent: scaledFR)
                faceRGB = rgb
                faceLuma = 0.299 * rgb.0 + 0.587 * rgb.1 + 0.114 * rgb.2
            }
        }

        var histData = [Float](repeating: 0, count: 64 * 4)
        if let histFilter = CIFilter(name: "CIAreaHistogram", parameters: [
            kCIInputImageKey: small,
            kCIInputExtentKey: CIVector(cgRect: smallExtent),
            "inputCount": 64,
            "inputScale": 1.0
        ]), let histImg = histFilter.outputImage {
            context.render(
                histImg,
                toBitmap: &histData,
                rowBytes: 64 * 4 * MemoryLayout<Float>.size,
                bounds: CGRect(x: 0, y: 0, width: 64, height: 1),
                format: .RGBAf,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }

        var lumaBins = [Double](repeating: 0, count: 64)
        var totalWeight: Double = 0.0
        for i in 0..<64 {
            let v = Double(histData[i * 4]) * 0.299 + Double(histData[i * 4 + 1]) * 0.587 + Double(histData[i * 4 + 2]) * 0.114
            lumaBins[i] = max(0.0, v)
            totalWeight += lumaBins[i]
        }

        var p05: Double = 0.05
        var p95: Double = 0.95
        if totalWeight > 0.0001 {
            var acc: Double = 0.0
            var foundLow = false
            for i in 0..<64 {
                acc += lumaBins[i] / totalWeight
                if !foundLow && acc >= 0.04 {
                    p05 = Double(i) / 63.0
                    foundLow = true
                }
                if acc >= 0.96 {
                    p95 = Double(i) / 63.0
                    break
                }
            }
        }
        let dynamicSpan = max(0.15, p95 - p05)

        var next = baseSettings
        next.isBlackAndWhite = false
        next.aiSubjectExposure = 0.0
        next.aiSubjectContrast = 0.0
        next.aiSubjectTemp = 0.0
        next.aiSubjectSat = 0.0
        next.aiBgExposure = 0.0
        next.aiBgContrast = 0.0
        next.aiBgTemp = 0.0
        next.aiBgSat = 0.0

        let anchorLuma: Double
        if let fl = faceLuma {
            anchorLuma = fl * 0.55 + subLuma * 0.25 + overallLuma * 0.20
        } else if subject.hasPerson {
            anchorLuma = subLuma * 0.60 + overallLuma * 0.40
        } else {
            anchorLuma = overallLuma
        }

        let rbDiff = avgB - avgR
        let gExcess = avgG - (avgR + avgB) * 0.5
        var tempAdj = max(-20.0, min(20.0, rbDiff * 85.0))
        var tintAdj = max(-12.0, min(12.0, gExcess * 65.0))

        switch subject.sceneCategory {
        case .backlit:
            next.exposure = max(-0.25, min(0.55, (0.52 - overallLuma) * 1.1))
            next.highlights = 0.72
            next.shadows = 0.36
            next.contrast = 1.06
            next.clarity = 10.0
            next.dehaze = dynamicSpan < 0.65 ? 16.0 : 8.0
            next.vibrance = 0.20
            next.saturation = 1.03
            let diff = max(0.0, bgLuma - (faceLuma ?? subLuma))
            next.aiSubjectExposure = min(42.0, 14.0 + diff * 95.0)
            next.aiSubjectContrast = 8.0
            next.aiBgExposure = max(-22.0, -8.0 - diff * 35.0)
            next.aiBgSat = 8.0
            next.temperature = max(-14.0, min(14.0, tempAdj * 0.65))
            next.tint = max(-8.0, min(8.0, tintAdj * 0.5))

        case .outdoorFoliage:
            next.exposure = max(-0.45, min(0.65, (0.50 - anchorLuma) * 1.55))
            next.highlights = p95 > 0.88 ? 0.80 : 0.90
            next.shadows = p05 < 0.12 ? 0.26 : 0.14
            next.contrast = dynamicSpan < 0.62 ? 1.12 : 1.05
            next.clarity = 10.0
            next.dehaze = dynamicSpan < 0.62 ? 14.0 : 5.0
            next.vibrance = 0.16
            next.saturation = 1.00
            if let fRGB = faceRGB {
                let skinGreenBounce = fRGB.1 - (fRGB.0 * 0.76 + fRGB.2 * 0.24)
                tintAdj = max(-6.0, min(10.0, skinGreenBounce * 70.0))
                tempAdj = max(-10.0, min(14.0, (fRGB.2 - fRGB.0 + 0.14) * 55.0))
            } else {
                tintAdj = 2.0
                tempAdj = max(-8.0, min(12.0, tempAdj * 0.45))
            }
            next.temperature = tempAdj
            next.tint = tintAdj
            if subject.hasPerson && subLuma < bgLuma - 0.05 {
                next.aiSubjectExposure = min(22.0, (bgLuma - subLuma) * 85.0)
            }

        case .goldenHour:
            next.exposure = max(-0.40, min(0.65, (0.49 - anchorLuma) * 1.45))
            next.highlights = 0.78
            next.shadows = 0.28
            next.contrast = 1.07
            next.clarity = 8.0
            next.dehaze = 6.0
            next.vibrance = 0.22
            next.saturation = 1.03
            next.temperature = max(-8.0, min(12.0, tempAdj * 0.35))
            next.tint = max(-5.0, min(8.0, tintAdj * 0.40))
            if subject.hasPerson {
                next.aiSubjectExposure = subLuma < 0.44 ? min(24.0, (0.48 - subLuma) * 90.0) : 4.0
                next.aiSubjectTemp = -4.0
            }

        case .outdoorBright:
            next.exposure = max(-0.60, min(0.35, (0.50 - anchorLuma) * 1.45))
            next.highlights = 0.74
            next.shadows = 0.24
            next.contrast = 1.04
            next.clarity = 8.0
            next.dehaze = 6.0
            next.vibrance = 0.18
            next.saturation = 1.02
            next.temperature = max(-14.0, min(16.0, tempAdj * 0.70))
            next.tint = max(-8.0, min(8.0, tintAdj * 0.55))

        case .outdoorSoft:
            next.exposure = max(-0.40, min(0.70, (0.51 - anchorLuma) * 1.60))
            next.highlights = 0.88
            next.shadows = 0.18
            next.contrast = dynamicSpan < 0.65 ? 1.14 : 1.06
            next.clarity = 12.0
            next.dehaze = dynamicSpan < 0.65 ? 16.0 : 6.0
            next.vibrance = 0.20
            next.saturation = 1.03
            next.temperature = max(-10.0, min(18.0, tempAdj * 0.70 + 4.0))
            next.tint = max(-8.0, min(8.0, tintAdj * 0.55))

        case .indoorWarm:
            next.exposure = max(-0.35, min(0.75, (0.48 - anchorLuma) * 1.65))
            next.highlights = 0.84
            next.shadows = 0.26
            next.contrast = 1.06
            next.clarity = 8.0
            next.dehaze = 4.0
            next.vibrance = 0.14
            next.saturation = 0.98
            next.temperature = max(-22.0, min(6.0, tempAdj * 0.75))
            next.tint = max(-8.0, min(10.0, tintAdj * 0.55))
            next.detailNoiseReduce = 10.0
            if subject.hasPerson {
                next.aiSubjectTemp = -8.0
                next.aiSubjectExposure = subLuma < 0.45 ? min(18.0, (0.48 - subLuma) * 75.0) : 0.0
            }

        case .indoorNeutral:
            next.exposure = max(-0.40, min(0.70, (0.49 - anchorLuma) * 1.60))
            next.highlights = 0.86
            next.shadows = 0.22
            next.contrast = 1.06
            next.clarity = 8.0
            next.dehaze = 5.0
            next.vibrance = 0.16
            next.saturation = 1.02
            next.temperature = max(-16.0, min(16.0, tempAdj * 0.65))
            next.tint = max(-10.0, min(10.0, tintAdj * 0.55))
            next.detailNoiseReduce = 8.0

        case .nightLowLight:
            next.exposure = max(-0.15, min(0.85, (0.36 - anchorLuma) * 1.55))
            next.highlights = 0.78
            next.shadows = 0.34
            next.contrast = 1.05
            next.clarity = 6.0
            next.dehaze = 4.0
            next.vibrance = 0.15
            next.saturation = 1.00
            next.temperature = max(-14.0, min(10.0, tempAdj * 0.45))
            next.tint = max(-6.0, min(6.0, tintAdj * 0.40))
            next.detailNoiseReduce = 18.0
            if subject.hasPerson {
                next.aiSubjectExposure = min(30.0, max(8.0, (0.42 - (faceLuma ?? subLuma)) * 85.0))
            }

        case .studioClean:
            next.exposure = max(-0.45, min(0.55, (0.53 - anchorLuma) * 1.40))
            next.highlights = 0.88
            next.shadows = 0.14
            next.contrast = 1.08
            next.clarity = 10.0
            next.dehaze = 4.0
            next.vibrance = 0.14
            next.saturation = 1.01
            next.temperature = max(-14.0, min(14.0, tempAdj * 0.65))
            next.tint = max(-8.0, min(8.0, tintAdj * 0.55))

        case .balanced:
            next.exposure = max(-0.55, min(0.75, (0.50 - anchorLuma) * 1.60))
            next.highlights = p95 > 0.90 ? 0.82 : 0.92
            next.shadows = p05 < 0.12 ? 0.25 : 0.12
            next.contrast = dynamicSpan < 0.65 ? min(1.18, 1.0 + (0.68 - dynamicSpan) * 0.42) : 1.05
            next.clarity = 10.0
            next.dehaze = dynamicSpan < 0.65 ? min(20.0, (0.68 - dynamicSpan) * 45.0) : 5.0
            next.vibrance = 0.18
            next.saturation = 1.02
            next.temperature = max(-18.0, min(18.0, tempAdj * 0.65))
            next.tint = max(-10.0, min(10.0, tintAdj * 0.55))
        }

        next.whites = p95 < 0.84 ? min(28.0, (0.88 - p95) * 115.0) : 0.0
        next.blacks = p05 > 0.14 ? max(-26.0, -(p05 - 0.10) * 110.0) : 0.0
        next.texture = 6.0

        return (next, subject.sceneSummary)
    }

    // MARK: - Main Render Pipeline (Supports Instant 60fps Preview & Full-Res Export)

    func render(
        image: UIImage,
        settings: ColorSettings,
        lut: CubeLUTData?,
        allowAnalysis: Bool = true
    ) -> (UIImage, SubjectAnalysisResult) {
        guard let oriented = normalizedCIImage(from: image) else {
            return (image, .empty)
        }
        var current = oriented
        let extent = oriented.extent
        let resScale = Float(max(extent.width, extent.height) / 1000.0)

        // MARK: - 1. Chỉnh màu & ánh sáng tổng thể (GPU instant)
        if abs(settings.exposure) > 0.001 {
            let filter = CIFilter.exposureAdjust()
            filter.inputImage = current
            filter.ev = Float(settings.exposure)
            if let out = filter.outputImage { current = out }
        }

        if abs(settings.temperature) > 0.1 || abs(settings.tint) > 0.1 {
            let filter = CIFilter.temperatureAndTint()
            filter.inputImage = current
            filter.neutral = CIVector(x: 6500, y: 0)
            filter.targetNeutral = CIVector(
                x: 6500 + CGFloat(settings.temperature * 35.0),
                y: CGFloat(settings.tint * 1.5)
            )
            if let out = filter.outputImage { current = out }
        }

        if abs(settings.contrast - 1.0) > 0.001 || abs(settings.saturation - 1.0) > 0.001 {
            let filter = CIFilter.colorControls()
            filter.inputImage = current
            filter.contrast = Float(settings.contrast)
            filter.saturation = Float(settings.saturation)
            if let out = filter.outputImage { current = out }
        }

        if abs(settings.vibrance) > 0.001 {
            let filter = CIFilter.vibrance()
            filter.inputImage = current
            filter.amount = Float(settings.vibrance)
            if let out = filter.outputImage { current = out }
        }

        let clampedHighlightRecover = max(0.0, min(1.0, settings.highlights))
        let positiveHighlightBoost = max(0.0, settings.highlights - 1.0)

        if abs(clampedHighlightRecover - 1.0) > 0.001 || abs(settings.shadows) > 0.001 {
            let filter = CIFilter.highlightShadowAdjust()
            filter.inputImage = current
            filter.highlightAmount = Float(clampedHighlightRecover)
            filter.shadowAmount = Float(settings.shadows)
            if let out = filter.outputImage { current = out }
        }

        if abs(settings.whites) > 0.5 || abs(settings.blacks) > 0.5 ||
           abs(settings.curveHighlights) > 0.5 || abs(settings.curveMidtones) > 0.5 || abs(settings.curveShadows) > 0.5 ||
           positiveHighlightBoost > 0.005 {
            let curve = CIFilter.toneCurve()
            curve.inputImage = current
            let bShift = CGFloat(settings.blacks / 100.0) * 0.18
            let sShift = CGFloat(settings.curveShadows / 100.0) * 0.18
            let mShift = CGFloat(settings.curveMidtones / 100.0) * 0.18
            let hShift = CGFloat(settings.curveHighlights / 100.0) * 0.18 + CGFloat(positiveHighlightBoost) * 0.20
            let wShift = CGFloat(settings.whites / 100.0) * 0.18 + CGFloat(positiveHighlightBoost) * 0.08

            curve.point0 = CGPoint(x: 0.0, y: max(0.0, min(0.35, 0.0 + bShift)))
            curve.point1 = CGPoint(x: 0.25, y: max(0.05, min(0.55, 0.25 + sShift + bShift * 0.4)))
            curve.point2 = CGPoint(x: 0.50, y: max(0.15, min(0.85, 0.50 + mShift)))
            curve.point3 = CGPoint(x: 0.75, y: max(0.45, min(0.96, 0.75 + hShift + wShift * 0.4)))
            curve.point4 = CGPoint(x: 1.0, y: max(0.65, min(1.0, 1.0 + wShift)))
            if let out = curve.outputImage { current = out }
        }

        if abs(settings.dehaze) > 0.5 {
            let d = Float(settings.dehaze / 100.0)
            let cc = CIFilter.colorControls()
            cc.inputImage = current
            cc.contrast = max(0.65, min(1.45, 1.0 + d * 0.28))
            cc.saturation = max(0.5, min(1.5, 1.0 + d * 0.22))
            if let out = cc.outputImage { current = out }

            let gamma = CIFilter.gammaAdjust()
            gamma.inputImage = current
            gamma.power = max(0.65, min(1.45, 1.0 + d * 0.22))
            if let out = gamma.outputImage { current = out }
        }

        if abs(settings.texture) > 0.5 {
            if settings.texture > 0 {
                let usm = CIFilter.unsharpMask()
                usm.inputImage = current.clampedToExtent()
                usm.radius = max(1.0, resScale * 2.0)
                usm.intensity = Float(settings.texture / 100.0) * 0.85
                if let out = usm.outputImage?.cropped(to: extent) { current = out }
            } else {
                let soft = CIFilter.gaussianBlur()
                soft.inputImage = current.clampedToExtent()
                soft.radius = max(0.8, resScale * Float(-settings.texture / 100.0) * 2.5)
                if let blurred = soft.outputImage?.cropped(to: extent) {
                    let mix = CIFilter.dissolveTransition()
                    mix.inputImage = current
                    mix.targetImage = blurred
                    mix.time = Float(-settings.texture / 100.0) * 0.45
                    if let out = mix.outputImage { current = out }
                }
            }
        }

        if abs(settings.clarity) > 0.5 {
            if settings.clarity > 0 {
                let usm = CIFilter.unsharpMask()
                usm.inputImage = current.clampedToExtent()
                usm.radius = max(8.0, resScale * 18.0)
                usm.intensity = Float(settings.clarity / 100.0) * 0.75
                if let out = usm.outputImage?.cropped(to: extent) { current = out }
            } else {
                let bloom = CIFilter.bloom()
                bloom.inputImage = current.clampedToExtent()
                bloom.radius = max(6.0, resScale * 14.0)
                bloom.intensity = Float(-settings.clarity / 100.0) * 0.45
                if let out = bloom.outputImage?.cropped(to: extent) { current = out }
            }
        }

        if settings.isBlackAndWhite {
            let bw = CIFilter.colorControls()
            bw.inputImage = current
            bw.saturation = 0.0
            if let out = bw.outputImage { current = out }
        }

        // MARK: - 2. 3D LUT (.cube)
        if let lut = lut, settings.lutIntensity > 0.01 {
            let cube = CIFilter.colorCubeWithColorSpace()
            cube.inputImage = current
            cube.cubeDimension = Float(lut.dimension)
            cube.cubeData = lut.data
            cube.colorSpace = CGColorSpaceCreateDeviceRGB()
            if let lutImage = cube.outputImage {
                if settings.lutIntensity < 0.99 {
                    let blend = CIFilter.dissolveTransition()
                    blend.inputImage = current
                    blend.targetImage = lutImage
                    blend.time = Float(settings.lutIntensity)
                    if let out = blend.outputImage { current = out }
                } else {
                    current = lutImage
                }
            }
        }

        // MARK: - 3. AI Regional, Skin & Reshape (uses cached analysis for instant 60fps!)
        let needsAI = settings.hasAnyRegionalAIAdjustment || settings.hasAnySkinAdjustment || settings.hasAnyReshapeAdjustment
        let subjectInfo: SubjectAnalysisResult
        if let cached = cachedSubjectAnalysis(for: image) {
            subjectInfo = cached
        } else if needsAI || allowAnalysis {
            subjectInfo = analyzeSubject(for: image)
        } else {
            subjectInfo = .empty
        }

        if settings.hasAnyRegionalAIAdjustment, let personMask = subjectInfo.personMask {
            current = applyAIRegionalGrading(
                base: current,
                extent: extent,
                resScale: resScale,
                personMask: personMask,
                settings: settings
            )
        }

        if settings.hasAnySkinAdjustment, let personMask = subjectInfo.personMask {
            current = applyAISubjectSkinRetouch(
                base: current,
                extent: extent,
                resScale: resScale,
                personMask: personMask,
                subject: subjectInfo,
                settings: settings
            )
        }

        // MARK: - 4. Localized 2D Smooth Displacement Mesh Reshape (Zero Stripes, Zero Aspect-Ratio Squash!)
        if settings.hasAnyReshapeAdjustment {
            current = applyLocalizedDisplacementReshape(
                base: current,
                extent: extent,
                subject: subjectInfo,
                settings: settings
            )
        }

        // MARK: - 5. Chi tiết & Hiệu ứng
        if settings.detailNoiseReduce > 0.5 {
            let nr = CIFilter.noiseReduction()
            nr.inputImage = current
            nr.noiseLevel = Float(settings.detailNoiseReduce / 100.0) * 0.06
            nr.sharpness = 0.45
            if let out = nr.outputImage { current = out }
        }

        if settings.detailSharpen > 0.5 {
            let sharp = CIFilter.sharpenLuminance()
            sharp.inputImage = current
            sharp.sharpness = Float(settings.detailSharpen / 100.0) * 1.4
            if let out = sharp.outputImage { current = out }
        }

        if abs(settings.effectVignette) > 0.5 {
            let vig = CIFilter.vignette()
            vig.inputImage = current
            vig.intensity = Float(-settings.effectVignette / 100.0) * 1.8
            vig.radius = Float(max(extent.width, extent.height) * 0.0025 + 1.4)
            if let out = vig.outputImage?.cropped(to: extent) { current = out }
        }

        if settings.effectGrain > 0.5 {
            let noiseGen = CIFilter.randomGenerator()
            if let rawNoise = noiseGen.outputImage?.cropped(to: extent) {
                let grayNoise = CIFilter.colorControls()
                grayNoise.inputImage = rawNoise
                grayNoise.saturation = 0.0
                if let monoNoise = grayNoise.outputImage {
                    let softLight = CIFilter.softLightBlendMode()
                    softLight.inputImage = monoNoise
                    softLight.backgroundImage = current
                    if let grained = softLight.outputImage?.cropped(to: extent) {
                        let mix = CIFilter.dissolveTransition()
                        mix.inputImage = current
                        mix.targetImage = grained
                        mix.time = Float(settings.effectGrain / 100.0) * 0.25
                        if let out = mix.outputImage { current = out }
                    }
                }
            }
        }

        guard let cgImage = context.createCGImage(current, from: extent) else {
            return (image, subjectInfo)
        }
        var finalImage = UIImage(cgImage: cgImage)

        if settings.rotationQuarters % 4 != 0 || settings.flipHorizontal || settings.cropAspectIndex != 0 {
            finalImage = applyCropAndRotate(
                image: finalImage,
                quarters: settings.rotationQuarters,
                flipH: settings.flipHorizontal,
                aspectIndex: settings.cropAspectIndex
            )
        }

        return (finalImage, subjectInfo)
    }

    // MARK: - AI Theo vùng (Chủ thể vs Hậu cảnh)

    private func applyAIRegionalGrading(
        base: CIImage,
        extent: CGRect,
        resScale: Float,
        personMask: CIImage,
        settings: ColorSettings
    ) -> CIImage {
        var result = base
        let softMaskFilter = CIFilter.gaussianBlur()
        softMaskFilter.inputImage = personMask.clampedToExtent()
        softMaskFilter.radius = max(1.8, resScale * 3.5)
        let subjectMask = softMaskFilter.outputImage?.cropped(to: extent) ?? personMask

        if abs(settings.aiSubjectExposure) > 0.5 || abs(settings.aiSubjectContrast) > 0.5 ||
           abs(settings.aiSubjectTemp) > 0.5 || abs(settings.aiSubjectSat) > 0.5 {
            var sub = result
            if abs(settings.aiSubjectExposure) > 0.5 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = sub
                f.ev = Float(settings.aiSubjectExposure / 100.0) * 1.4
                if let out = f.outputImage { sub = out }
            }
            if abs(settings.aiSubjectContrast) > 0.5 || abs(settings.aiSubjectSat) > 0.5 {
                let f = CIFilter.colorControls()
                f.inputImage = sub
                f.contrast = max(0.5, min(1.5, 1.0 + Float(settings.aiSubjectContrast / 100.0) * 0.38))
                f.saturation = max(0.0, min(2.0, 1.0 + Float(settings.aiSubjectSat / 100.0) * 0.65))
                if let out = f.outputImage { sub = out }
            }
            if abs(settings.aiSubjectTemp) > 0.5 {
                let f = CIFilter.temperatureAndTint()
                f.inputImage = sub
                f.neutral = CIVector(x: 6500, y: 0)
                f.targetNeutral = CIVector(x: 6500 + CGFloat(settings.aiSubjectTemp * 26.0), y: 0)
                if let out = f.outputImage { sub = out }
            }
            let blend = CIFilter.blendWithMask()
            blend.inputImage = sub
            blend.backgroundImage = result
            blend.maskImage = subjectMask
            if let out = blend.outputImage?.cropped(to: extent) { result = out }
        }

        if abs(settings.aiBgExposure) > 0.5 || abs(settings.aiBgContrast) > 0.5 ||
           abs(settings.aiBgTemp) > 0.5 || abs(settings.aiBgSat) > 0.5 {
            var bg = result
            if abs(settings.aiBgExposure) > 0.5 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = bg
                f.ev = Float(settings.aiBgExposure / 100.0) * 1.4
                if let out = f.outputImage { bg = out }
            }
            if abs(settings.aiBgContrast) > 0.5 || abs(settings.aiBgSat) > 0.5 {
                let f = CIFilter.colorControls()
                f.inputImage = bg
                f.contrast = max(0.5, min(1.5, 1.0 + Float(settings.aiBgContrast / 100.0) * 0.38))
                f.saturation = max(0.0, min(2.0, 1.0 + Float(settings.aiBgSat / 100.0) * 0.65))
                if let out = f.outputImage { bg = out }
            }
            if abs(settings.aiBgTemp) > 0.5 {
                let f = CIFilter.temperatureAndTint()
                f.inputImage = bg
                f.neutral = CIVector(x: 6500, y: 0)
                f.targetNeutral = CIVector(x: 6500 + CGFloat(settings.aiBgTemp * 26.0), y: 0)
                if let out = f.outputImage { bg = out }
            }
            let inv = CIFilter.colorInvert()
            inv.inputImage = subjectMask
            if let bgMask = inv.outputImage?.cropped(to: extent) {
                let blend = CIFilter.blendWithMask()
                blend.inputImage = bg
                blend.backgroundImage = result
                blend.maskImage = bgMask
                if let out = blend.outputImage?.cropped(to: extent) { result = out }
            }
        }

        return result
    }

    // MARK: - Crisp, Pore-Preserving, Luminous Natural Skin Retouching (Zero Plastic Blur!)

    private func applyAISubjectSkinRetouch(
        base: CIImage,
        extent: CGRect,
        resScale: Float,
        personMask: CIImage,
        subject: SubjectAnalysisResult,
        settings: ColorSettings
    ) -> CIImage {
        let master = Float(max(0.0, min(1.0, settings.skinMasterLevel / 100.0)))
        var skin = base

        // 1. Edge-Preserving Blemish & Blotch Evening (preserves real facial edges & never turns skin muddy!)
        let smoothNorm = max(0.0, min(1.0, Float((settings.skinSmooth * 0.75 + max(0, settings.skinMidBand) * 0.65) / 100.0)))
        if smoothNorm > 0.01 {
            // CINoiseReduction smooths flat blotches/acne while keeping high-contrast edges (eyebrows, nostrils, jaw) sharp!
            let edgeNR = CIFilter.noiseReduction()
            edgeNR.inputImage = skin
            edgeNR.noiseLevel = 0.015 + smoothNorm * 0.045
            edgeNR.sharpness = 0.55
            let nrOut = edgeNR.outputImage ?? skin

            // Subtle mid-radius evening capped at 0.36 max blend so real skin grain is NEVER erased!
            let blurMid = CIFilter.gaussianBlur()
            blurMid.inputImage = nrOut.clampedToExtent()
            blurMid.radius = max(1.2, resScale * (1.8 + smoothNorm * 3.4))
            if let blurredMid = blurMid.outputImage?.cropped(to: extent) {
                let mixMid = CIFilter.dissolveTransition()
                mixMid.inputImage = nrOut
                mixMid.targetImage = blurredMid
                mixMid.time = min(0.36, smoothNorm * 0.34)
                if let out = mixMid.outputImage { skin = out }
            }
        }

        // 2. Coarse Color Evening (subtle blotch neutralization, max 0.24 blend)
        let coarseNorm = max(0.0, min(1.0, Float((settings.skinEvenness * 0.60 + max(0, settings.skinCoarseBand) * 0.65) / 100.0)))
        if coarseNorm > 0.01 {
            let blurCoarse = CIFilter.gaussianBlur()
            blurCoarse.inputImage = skin.clampedToExtent()
            blurCoarse.radius = max(3.5, resScale * (6.5 + coarseNorm * 8.0))
            if let blurredCoarse = blurCoarse.outputImage?.cropped(to: extent) {
                let mixCoarse = CIFilter.dissolveTransition()
                mixCoarse.inputImage = skin
                mixCoarse.targetImage = blurredCoarse
                mixCoarse.time = min(0.24, coarseNorm * 0.22)
                if let out = mixCoarse.outputImage { skin = out }
            }
        }

        // 3. Crisp Micro-Pore & Real Texture Restoration (automatic when smoothing is active!)
        let fineNorm = Float(settings.skinFineDetail / 100.0)
        if smoothNorm > 0.05 || fineNorm > 0.02 {
            let usm = CIFilter.unsharpMask()
            usm.inputImage = skin.clampedToExtent()
            usm.radius = max(0.8, resScale * 1.25)
            // Automatically restore fine natural skin pores proportional to smoothing + user's fineDetail
            let autoPoreRestore = smoothNorm * 0.42
            let finalIntensity = max(0.0, min(1.15, autoPoreRestore + max(0.0, fineNorm) * 0.70))
            if finalIntensity > 0.02 {
                usm.intensity = finalIntensity
                if let out = usm.outputImage?.cropped(to: extent) { skin = out }
            }
        } else if fineNorm < -0.02 {
            let soft = CIFilter.gaussianBlur()
            soft.inputImage = skin.clampedToExtent()
            soft.radius = max(0.8, resScale * (-fineNorm) * 2.0)
            if let blurred = soft.outputImage?.cropped(to: extent) {
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = skin
                mix.targetImage = blurred
                mix.time = min(0.35, (-fineNorm) * 0.35)
                if let out = mix.outputImage { skin = out }
            }
        }

        // 4. Translucent Luminous Skin Lift ("Da trong tự nhiên")
        let brightShift = Float(settings.skinBrighten / 100.0)
        if abs(brightShift) > 0.01 {
            let curve = CIFilter.toneCurve()
            curve.inputImage = skin
            let lift = CGFloat(brightShift) * 0.10
            curve.point0 = CGPoint(x: 0.0, y: 0.0)
            curve.point1 = CGPoint(x: 0.25, y: max(0.10, min(0.40, 0.25 + lift * 0.75)))
            curve.point2 = CGPoint(x: 0.50, y: max(0.30, min(0.70, 0.50 + lift)))
            curve.point3 = CGPoint(x: 0.75, y: max(0.60, min(0.90, 0.75 + lift * 0.60)))
            curve.point4 = CGPoint(x: 1.0, y: 1.0)
            if let out = curve.outputImage { skin = out }
        }

        let skinContrastVal = 1.0 + Float(settings.skinContrast / 100.0) * 0.26
        let skinSatVal = 1.0 + Float(settings.skinSaturation / 100.0) * 0.32
        if abs(skinContrastVal - 1.0) > 0.01 || abs(skinSatVal - 1.0) > 0.01 {
            let cc = CIFilter.colorControls()
            cc.inputImage = skin
            cc.contrast = max(0.65, min(1.38, skinContrastVal))
            cc.saturation = max(0.55, min(1.45, skinSatVal))
            if let out = cc.outputImage { skin = out }
        }

        // 5. Sắc da tự nhiên (Hồng đào <-> Ấm mật ong)
        if abs(settings.skinToneShift) > 1.0 {
            let shift = Float(settings.skinToneShift / 100.0)
            let tone = CIFilter.temperatureAndTint()
            tone.inputImage = skin
            tone.neutral = CIVector(x: 6500, y: 0)
            tone.targetNeutral = CIVector(
                x: 6500 + CGFloat(shift * 620.0),
                y: CGFloat(-shift * 16.0)
            )
            if let out = tone.outputImage { skin = out }
        }

        // 6. Quầng thâm / Vùng tối & Giảm bóng dầu
        let shadowLift = Float((settings.skinDarkCircles * 0.65 + settings.skinShadows * 0.55) / 100.0)
        let highlightControl = 1.0 - Float((settings.skinReduceShine * 0.50 - settings.skinHighlights * 0.35) / 100.0)
        if abs(shadowLift) > 0.01 || abs(highlightControl - 1.0) > 0.01 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = skin
            hs.shadowAmount = max(-0.70, min(0.85, shadowLift))
            hs.highlightAmount = max(0.45, min(1.0, highlightControl))
            if let out = hs.outputImage { skin = out }
        }

        if settings.skinGlow > 1.0 {
            let bloom = CIFilter.bloom()
            bloom.inputImage = skin.clampedToExtent()
            bloom.radius = max(2.5, resScale * 5.5)
            bloom.intensity = Float(settings.skinGlow / 100.0) * 0.32
            if let bloomed = bloom.outputImage?.cropped(to: extent) {
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = skin
                mix.targetImage = bloomed
                mix.time = Float(settings.skinGlow / 100.0) * 0.35
                if let out = mix.outputImage { skin = out }
            }
        }

        // 7. Triple-Precision Skin Mask (RMBG/Vision Person × Adaptive Skin LUT × Eye/Brow/Lip Protection + BiSeNet FaceParsing)
        let skinColorCube = CIFilter.colorCubeWithColorSpace()
        skinColorCube.inputImage = base
        skinColorCube.cubeDimension = Float(skinCubeDim)
        skinColorCube.cubeData = subject.adaptiveSkinCubeData ?? defaultSkinCubeData
        skinColorCube.colorSpace = CGColorSpaceCreateDeviceRGB()

        var combinedMask = personMask
        if let skinColorMask = skinColorCube.outputImage {
            let mult = CIFilter.multiplyCompositing()
            mult.inputImage = combinedMask
            mult.backgroundImage = skinColorMask
            if let intersected = mult.outputImage?.cropped(to: extent) {
                combinedMask = intersected
            }
        }

        if let featureProtect = subject.faceFeatureExclusionMask {
            let multFeat = CIFilter.multiplyCompositing()
            multFeat.inputImage = combinedMask
            multFeat.backgroundImage = featureProtect
            if let protectedMask = multFeat.outputImage?.cropped(to: extent) {
                combinedMask = protectedMask
            }
        }

        if let neuralFaceSkin = subject.coreMLFaceSkinMask {
            let lighten = CIFilter.lightenBlendMode()
            lighten.inputImage = neuralFaceSkin
            lighten.backgroundImage = combinedMask
            if let fused = lighten.outputImage?.cropped(to: extent) {
                combinedMask = fused
            }
        }

        let featherRadius = max(1.0, resScale * Float(settings.skinMaskFeather / 100.0) * 3.5)
        let feather = CIFilter.gaussianBlur()
        feather.inputImage = combinedMask.clampedToExtent()
        feather.radius = featherRadius
        let finalMask = feather.outputImage?.cropped(to: extent) ?? combinedMask

        let maskedBlend = CIFilter.blendWithMask()
        maskedBlend.inputImage = skin
        maskedBlend.backgroundImage = base
        maskedBlend.maskImage = finalMask
        guard let maskedOut = maskedBlend.outputImage?.cropped(to: extent) else {
            return base
        }

        if master < 0.99 {
            let masterMix = CIFilter.dissolveTransition()
            masterMix.inputImage = base
            masterMix.targetImage = maskedOut
            masterMix.time = master
            return masterMix.outputImage ?? maskedOut
        }
        return maskedOut
    }

    // MARK: - Pure CPU Top-Left RGBA8 CGImage 2D Mesh/Liquify Warp (Zero CoreImage/Metal Y-Flip Traps!)

    private func applyLocalizedDisplacementReshape(
        base: CIImage,
        extent: CGRect,
        subject: SubjectAnalysisResult,
        settings: ColorSettings
    ) -> CIImage {
        let w = extent.width
        let h = extent.height
        let texW = Int(w.rounded())
        let texH = Int(h.rounded())
        guard texW > 16, texH > 16 else { return base }

        // Scale factors in case subject.imageExtent ever differs from current extent
        let subW = subject.imageExtent.width > 1 ? subject.imageExtent.width : w
        let subH = subject.imageExtent.height > 1 ? subject.imageExtent.height : h
        let sx = w / subW
        let sy = h / subH

        // Exact same proven coordinate conversion as `Khung AI`:
        // Vision/CIImage (origin BOTTOM-LEFT) -> CGContext RGBA8 (origin TOP-LEFT: y=0 at TOP, y=h at BOTTOM)
        @inline(__always)
        func toTopLeft(_ pt: CGPoint) -> CGPoint {
            return CGPoint(x: pt.x * sx, y: h - (pt.y * sy))
        }

        // Grid resolution for smooth C2-continuous 2D mesh displacement in TOP-LEFT PIXELS (src = dst + disp)
        let gridW = 144
        let gridH = max(72, Int((Double(gridW) * Double(h / w)).rounded()))
        let gridCount = gridW * gridH
        var dispX = [Float](repeating: 0, count: gridCount)
        var dispY = [Float](repeating: 0, count: gridCount)

        let fwImg = Float(w)
        let fhImg = Float(h)
        let cellW = fwImg / Float(gridW - 1)
        let cellH = fhImg / Float(gridH - 1)

        // 1. Localized C2-smooth directional push in TOP-LEFT PIXEL coords:
        // Visually pushes pixels near `center` by +(pushX, pushY) pixels -> inverse-map samples from -(pushX, pushY).
        func addPush(center: CGPoint, radius: CGFloat, pushX: Float, pushY: Float) {
            let r = Float(radius)
            guard r > 3.0, (abs(pushX) > 0.05 || abs(pushY) > 0.05) else { return }
            let cx = Float(center.x)
            let cy = Float(center.y)
            let invR2 = 1.0 / (r * r)

            let minGX = max(0, Int(floor((cx - r) / cellW)))
            let maxGX = min(gridW - 1, Int(ceil((cx + r) / cellW)))
            let minGY = max(0, Int(floor((cy - r) / cellH)))
            let maxGY = min(gridH - 1, Int(ceil((cy + r) / cellH)))
            guard minGX <= maxGX, minGY <= maxGY else { return }

            for gy in minGY...maxGY {
                let py = Float(gy) * cellH
                let dy = py - cy
                let dy2 = dy * dy
                let rowOff = gy * gridW
                for gx in minGX...maxGX {
                    let px = Float(gx) * cellW
                    let dx = px - cx
                    let r2 = (dx * dx + dy2) * invR2
                    if r2 < 1.0 {
                        let t = 1.0 - r2
                        let wgt = t * t
                        dispX[rowOff + gx] -= pushX * wgt
                        dispY[rowOff + gx] -= pushY * wgt
                    }
                }
            }
        }

        // 2. Localized C2-smooth radial shrink/enlarge in TOP-LEFT PIXEL coords:
        // `strength > 0` = SHRINK/PINCH (samples farther from center); `strength < 0` = ENLARGE/BLOAT (samples closer to center).
        func addRadial(center: CGPoint, radius: CGFloat, strength: Float) {
            let r = Float(radius)
            guard r > 3.0, abs(strength) > 0.001 else { return }
            let cx = Float(center.x)
            let cy = Float(center.y)
            let invR2 = 1.0 / (r * r)

            let minGX = max(0, Int(floor((cx - r) / cellW)))
            let maxGX = min(gridW - 1, Int(ceil((cx + r) / cellW)))
            let minGY = max(0, Int(floor((cy - r) / cellH)))
            let maxGY = min(gridH - 1, Int(ceil((cy + r) / cellH)))
            guard minGX <= maxGX, minGY <= maxGY else { return }

            for gy in minGY...maxGY {
                let py = Float(gy) * cellH
                let dy = py - cy
                let dy2 = dy * dy
                let rowOff = gy * gridW
                for gx in minGX...maxGX {
                    let px = Float(gx) * cellW
                    let dx = px - cx
                    let r2 = (dx * dx + dy2) * invR2
                    if r2 < 1.0 {
                        let t = 1.0 - r2
                        let wgt = t * t * strength
                        dispX[rowOff + gx] += dx * wgt
                        dispY[rowOff + gx] += dy * wgt
                    }
                }
            }
        }

        // 3. Localized C2-smooth directional ellipse pinch/expand in TOP-LEFT PIXEL coords:
        // `axisAngle` is in top-left screen coords (0 = horizontal right, pi/2 = vertical down).
        // `strength > 0` = SLIM/PINCH along `axisAngle`; `strength < 0` = EXPAND along `axisAngle`.
        func addDirectionalPinch(center: CGPoint, rx: CGFloat, ry: CGFloat, axisAngle: CGFloat, strength: Float) {
            let frx = Float(rx)
            let fry = Float(ry)
            guard frx > 3.0, fry > 3.0, abs(strength) > 0.001 else { return }
            let cx = Float(center.x)
            let cy = Float(center.y)
            let cosA = Float(cos(axisAngle))
            let sinA = Float(sin(axisAngle))
            let maxR = max(frx, fry)

            let minGX = max(0, Int(floor((cx - maxR) / cellW)))
            let maxGX = min(gridW - 1, Int(ceil((cx + maxR) / cellW)))
            let minGY = max(0, Int(floor((cy - maxR) / cellH)))
            let maxGY = min(gridH - 1, Int(ceil((cy + maxR) / cellH)))
            guard minGX <= maxGX, minGY <= maxGY else { return }

            for gy in minGY...maxGY {
                let py = Float(gy) * cellH
                let relY = py - cy
                let rowOff = gy * gridW
                for gx in minGX...maxGX {
                    let px = Float(gx) * cellW
                    let relX = px - cx
                    let u = relX * cosA + relY * sinA
                    let v = -relX * sinA + relY * cosA
                    let nu = u / frx
                    let nv = v / fry
                    let r2 = nu * nu + nv * nv
                    if r2 < 1.0 {
                        let t = 1.0 - r2
                        let du = u * strength * t * t
                        dispX[rowOff + gx] += du * cosA
                        dispY[rowOff + gx] += du * sinA
                    }
                }
            }
        }

        // --- A. NẮN DÁNG AI (Tất cả tọa độ đều đã quy đổi chuẩn Top-Left giống Khung AI!) ---
        for body in subject.bodies {
            var jTL: [String: CGPoint] = [:]
            for (k, v) in body.joints {
                jTL[k] = toTopLeft(v)
            }

            let shW: CGFloat
            if let lSh = jTL["leftShoulder"], let rSh = jTL["rightShoulder"] {
                shW = max(12.0, hypot(rSh.x - lSh.x, rSh.y - lSh.y))
            } else if let lHip = jTL["leftHip"], let rHip = jTL["rightHip"] {
                shW = max(12.0, hypot(rHip.x - lHip.x, rHip.y - lHip.y) * 1.22)
            } else {
                shW = min(w, h) * 0.18
            }

            let hipW: CGFloat
            if let lHip = jTL["leftHip"], let rHip = jTL["rightHip"] {
                hipW = max(12.0, hypot(rHip.x - lHip.x, rHip.y - lHip.y))
            } else {
                hipW = shW * 0.85
            }

            let midShTL: CGPoint? = body.midShoulder.map { toTopLeft($0) }
            let midHipTL: CGPoint? = body.midHip.map { toTopLeft($0) }
            let waistTL: CGPoint? = body.waistCenter.map { toTopLeft($0) }
            let chestTL: CGPoint? = body.chestCenter.map { toTopLeft($0) }

            let torsoH: CGFloat
            let crossSpineAngle: CGFloat
            if let ms = midShTL, let mh = midHipTL {
                torsoH = max(20.0, hypot(mh.x - ms.x, mh.y - ms.y))
                // Spine runs from midSh -> midHip (downward in top-left); perpendicular is horizontal across body
                crossSpineAngle = atan2(mh.y - ms.y, mh.x - ms.x) - (.pi / 2.0)
            } else {
                torsoH = shW * 1.45
                crossSpineAngle = 0.0
            }

            // 1. Thon gọn cả người
            if abs(settings.bodySlim) > 0.5, let ms = midShTL, let mh = midHipTL {
                let s = Float(settings.bodySlim / 100.0) * 0.16
                let center = CGPoint(x: (ms.x + mh.x) * 0.5, y: mh.y)
                addDirectionalPinch(center: center, rx: max(shW, hipW) * 0.90, ry: torsoH * 1.15, axisAngle: crossSpineAngle, strength: s)
            }

            // 2. Vai (Đẩy 2 đầu vai vào tâm cổ vai, không kéo biến dạng cổ/mặt)
            if abs(settings.bodyShoulder) > 0.5, let lSh = jTL["leftShoulder"], let rSh = jTL["rightShoulder"] {
                let mid = CGPoint(x: (lSh.x + rSh.x) * 0.5, y: (lSh.y + rSh.y) * 0.5)
                let mag = Float(settings.bodyShoulder / 100.0) * Float(shW * 0.095)
                let rad = shW * 0.36

                let ldx = Float(mid.x - lSh.x)
                let ldy = Float(mid.y - lSh.y)
                let llen = max(1.0, hypot(ldx, ldy))
                addPush(center: lSh, radius: rad, pushX: (ldx / llen) * mag, pushY: (ldy / llen) * mag)

                let rdx = Float(mid.x - rSh.x)
                let rdy = Float(mid.y - rSh.y)
                let rlen = max(1.0, hypot(rdx, rdy))
                addPush(center: rSh, radius: rad, pushX: (rdx / rlen) * mag, pushY: (rdy / rlen) * mag)
            }

            // 3. Ngực
            if abs(settings.bodyChest) > 0.5, let chest = chestTL {
                let s = Float(-settings.bodyChest / 100.0) * 0.18
                addRadial(center: chest, radius: shW * 0.38, strength: s)
            }

            // 4. Eo
            if abs(settings.waistSlim) > 0.5, let waist = waistTL {
                let s = Float(settings.waistSlim / 100.0) * 0.28
                addDirectionalPinch(center: waist, rx: max(shW, hipW) * 0.72, ry: torsoH * 0.36, axisAngle: crossSpineAngle, strength: s)
            }

            // 5. Hông
            if abs(settings.bodyHips) > 0.5, let mh = midHipTL {
                let s = Float(-settings.bodyHips / 100.0) * 0.22
                addDirectionalPinch(center: mh, rx: max(shW, hipW) * 0.78, ry: torsoH * 0.34, axisAngle: crossSpineAngle, strength: s)
            }

            // 6. Bắp tay
            if abs(settings.bodyArms) > 0.5 {
                let s = Float(settings.bodyArms / 100.0) * 0.24
                if let a = jTL["leftShoulder"], let b = jTL["leftElbow"] {
                    let len = hypot(b.x - a.x, b.y - a.y)
                    if len > 12 {
                        let pt = CGPoint(x: a.x + (b.x - a.x) * 0.45, y: a.y + (b.y - a.y) * 0.45)
                        let perp = atan2(b.y - a.y, b.x - a.x) + (.pi / 2.0)
                        addDirectionalPinch(center: pt, rx: min(len * 0.30, shW * 0.25), ry: len * 0.42, axisAngle: perp, strength: s)
                    }
                }
                if let a = jTL["rightShoulder"], let b = jTL["rightElbow"] {
                    let len = hypot(b.x - a.x, b.y - a.y)
                    if len > 12 {
                        let pt = CGPoint(x: a.x + (b.x - a.x) * 0.45, y: a.y + (b.y - a.y) * 0.45)
                        let perp = atan2(b.y - a.y, b.x - a.x) + (.pi / 2.0)
                        addDirectionalPinch(center: pt, rx: min(len * 0.30, shW * 0.25), ry: len * 0.42, axisAngle: perp, strength: s)
                    }
                }
            }

            // 7. Đùi
            if abs(settings.bodyThighs) > 0.5 {
                let s = Float(settings.bodyThighs / 100.0) * 0.24
                if let a = jTL["leftHip"], let b = jTL["leftKnee"] {
                    let len = hypot(b.x - a.x, b.y - a.y)
                    if len > 16 {
                        let pt = CGPoint(x: a.x + (b.x - a.x) * 0.45, y: a.y + (b.y - a.y) * 0.45)
                        let perp = atan2(b.y - a.y, b.x - a.x) + (.pi / 2.0)
                        addDirectionalPinch(center: pt, rx: min(len * 0.32, hipW * 0.44), ry: len * 0.44, axisAngle: perp, strength: s)
                    }
                }
                if let a = jTL["rightHip"], let b = jTL["rightKnee"] {
                    let len = hypot(b.x - a.x, b.y - a.y)
                    if len > 16 {
                        let pt = CGPoint(x: a.x + (b.x - a.x) * 0.45, y: a.y + (b.y - a.y) * 0.45)
                        let perp = atan2(b.y - a.y, b.x - a.x) + (.pi / 2.0)
                        addDirectionalPinch(center: pt, rx: min(len * 0.32, hipW * 0.44), ry: len * 0.44, axisAngle: perp, strength: s)
                    }
                }
            }

            // 8. Bắp chân
            if abs(settings.bodyCalves) > 0.5 {
                let s = Float(settings.bodyCalves / 100.0) * 0.22
                if let a = jTL["leftKnee"], let b = jTL["leftAnkle"] {
                    let len = hypot(b.x - a.x, b.y - a.y)
                    if len > 14 {
                        let pt = CGPoint(x: a.x + (b.x - a.x) * 0.38, y: a.y + (b.y - a.y) * 0.38)
                        let perp = atan2(b.y - a.y, b.x - a.x) + (.pi / 2.0)
                        addDirectionalPinch(center: pt, rx: min(len * 0.25, hipW * 0.32), ry: len * 0.40, axisAngle: perp, strength: s)
                    }
                }
                if let a = jTL["rightKnee"], let b = jTL["rightAnkle"] {
                    let len = hypot(b.x - a.x, b.y - a.y)
                    if len > 14 {
                        let pt = CGPoint(x: a.x + (b.x - a.x) * 0.38, y: a.y + (b.y - a.y) * 0.38)
                        let perp = atan2(b.y - a.y, b.x - a.x) + (.pi / 2.0)
                        addDirectionalPinch(center: pt, rx: min(len * 0.25, hipW * 0.32), ry: len * 0.40, axisAngle: perp, strength: s)
                    }
                }
            }
        }

        // 9. Kéo dài chân (Chỉ kéo mượt vùng dưới hông `py > hipY` theo chiều dọc, tuyệt đối không bóp ngang!)
        if abs(settings.legStretch) > 0.5 {
            let stretchRatio = Float(settings.legStretch / 100.0) * 0.12
            var hipY: Float = Float(settings.legLinePosition) * fhImg
            if let primaryHip = subject.bodies.first?.midHip {
                let detY = Float(toTopLeft(primaryHip).y)
                if detY >= fhImg * 0.28 && detY <= fhImg * 0.82 {
                    hipY = detY
                }
            }
            let legSpan = max(20.0, fhImg - hipY)
            for gy in 0..<gridH {
                let py = Float(gy) * cellH
                if py > hipY {
                    let t = min(1.0, (py - hipY) / legSpan) // 0 tại hông -> 1 tại chân ảnh
                    let smoothT = t * t * (3.0 - 2.0 * t)
                    // Lấy mẫu ngược lên phía trên (srcY = py - dy) -> kéo dài phần chân xuống dưới mượt mà
                    let shiftUp = stretchRatio * legSpan * smoothT * 0.72
                    let rowOff = gy * gridW
                    for gx in 0..<gridW {
                        dispY[rowOff + gx] -= shiftUp
                    }
                }
            }
        }

        // --- B. NẮN MẶT & THU NHỎ ĐẦU AI (Tọa độ Top-Left: y nhỏ = trán, y lớn = cằm!) ---
        for face in subject.faces {
            let fw = face.rect.width * sx
            let fh = face.rect.height * sy
            let topY = h - (face.rect.maxY * sy)
            let bottomY = h - (face.rect.minY * sy)
            let leftX = face.rect.minX * sx
            let rightX = face.rect.maxX * sx
            let faceCenterX = (leftX + rightX) * 0.5
            let faceCenterY = (topY + bottomY) * 0.5
            let contourTL = face.contour.map { toTopLeft($0) }

            // In top-left coords, screen roll angle is `-face.rollAngle`
            let screenRoll = -face.rollAngle
            let rightVecX = Float(cos(screenRoll))
            let rightVecY = Float(sin(screenRoll))
            // Down vector (from forehead -> chin in top-left coords)
            let downVecX = Float(-sin(screenRoll))
            let downVecY = Float(cos(screenRoll))

            func pushFaceContourInward(point: CGPoint, radius: CGFloat, pixels: Float) {
                let toCenterX = Float(faceCenterX - point.x)
                let toCenterY = Float(faceCenterY - point.y)
                let proj = toCenterX * rightVecX + toCenterY * rightVecY
                let sign: Float = proj >= 0 ? 1.0 : -1.0
                addPush(center: point, radius: radius, pushX: rightVecX * sign * pixels, pushY: rightVecY * sign * pixels)
            }

            // 1. Thu nhỏ đầu (tâm đầu hơi cao hơn tâm mặt một chút -> y nhỏ hơn trong Top-Left)
            if abs(settings.headShrink) > 0.5 {
                let headCenter = CGPoint(x: faceCenterX, y: faceCenterY - fh * 0.10)
                addRadial(center: headCenter, radius: max(fw, fh) * 0.85, strength: Float(settings.headShrink / 100.0) * 0.14)
            }

            // 2. Thon mặt (Đẩy 2 bên má vào tâm mặt)
            if abs(settings.faceSlim) > 0.5 {
                let px = Float(settings.faceSlim / 100.0) * Float(fw * 0.065)
                let r = fw * 0.34
                let lCheek = contourTL.count >= 15 ? contourTL[2] : CGPoint(x: leftX + fw * 0.12, y: topY + fh * 0.55)
                let rCheek = contourTL.count >= 15 ? contourTL[contourTL.count - 3] : CGPoint(x: rightX - fw * 0.12, y: topY + fh * 0.55)
                pushFaceContourInward(point: lCheek, radius: r, pixels: px)
                pushFaceContourInward(point: rCheek, radius: r, pixels: px)
            }

            // 3. Hàm (Đẩy 2 bên xương hàm dưới vào tâm)
            if abs(settings.faceJaw) > 0.5 {
                let px = Float(settings.faceJaw / 100.0) * Float(fw * 0.070)
                let r = fw * 0.30
                let lJaw = contourTL.count >= 15 ? contourTL[5] : CGPoint(x: leftX + fw * 0.22, y: bottomY - fh * 0.20)
                let rJaw = contourTL.count >= 15 ? contourTL[contourTL.count - 6] : CGPoint(x: rightX - fw * 0.22, y: bottomY - fh * 0.20)
                pushFaceContourInward(point: lJaw, radius: r, pixels: px)
                pushFaceContourInward(point: rJaw, radius: r, pixels: px)
            }

            // 4. Cằm (+100 kéo cằm dài xuống dưới `+downVec`; -100 thu ngắn cằm lên trên `-downVec`)
            if abs(settings.faceChin) > 0.5 {
                let px = Float(settings.faceChin / 100.0) * Float(fh * 0.060)
                let chinPt = contourTL.count >= 9 ? contourTL[contourTL.count / 2] : CGPoint(x: faceCenterX, y: bottomY - fh * 0.05)
                addPush(center: chinPt, radius: fw * 0.26, pushX: downVecX * px, pushY: downVecY * px)
            }

            // 5. Trán (+100 hạ nhẹ chân tóc xuống dưới `+downVec`; -100 nâng trán cao lên `-downVec`)
            if abs(settings.faceForehead) > 0.5 {
                let px = Float(settings.faceForehead / 100.0) * Float(fh * 0.055)
                let fhPt = CGPoint(x: faceCenterX, y: topY + fh * 0.04)
                addPush(center: fhPt, radius: fw * 0.38, pushX: downVecX * px, pushY: downVecY * px)
            }

            // 6. Mắt to
            if abs(settings.faceBigEyes) > 0.5 {
                let s = Float(-settings.faceBigEyes / 100.0) * 0.22
                let eyeDist = face.eyeDistance * sx
                let r = max(fw * 0.14, eyeDist * 0.36)
                if let lEye = face.leftEyeCenter { addRadial(center: toTopLeft(lEye), radius: r, strength: s) }
                if let rEye = face.rightEyeCenter { addRadial(center: toTopLeft(rEye), radius: r, strength: s) }
            }

            // 7. Thon mũi
            if abs(settings.faceSlimNose) > 0.5, let nosePt = face.noseCenter {
                let s = Float(settings.faceSlimNose / 100.0) * 0.24
                addDirectionalPinch(center: toTopLeft(nosePt), rx: fw * 0.17, ry: fh * 0.15, axisAngle: screenRoll, strength: s)
            }

            // 8. Miệng
            if abs(settings.faceMouth) > 0.5, let mouthPt = face.mouthCenter {
                let s = Float(-settings.faceMouth / 100.0) * 0.20
                addRadial(center: toTopLeft(mouthPt), radius: fw * 0.20, strength: s)
            }

            // 9. Nụ cười (Nâng nhẹ 2 khoé miệng lên trên `-downVec` và hơi mở rộng ra ngoài)
            if abs(settings.faceSmile) > 0.5,
               let lCorner = face.mouthLeftCorner,
               let rCorner = face.mouthRightCorner {
                let liftPx = Float(settings.faceSmile / 100.0) * Float(fh * 0.040)
                let outPx = Float(settings.faceSmile / 100.0) * Float(fw * 0.012)
                let r = fw * 0.14
                addPush(
                    center: toTopLeft(lCorner),
                    radius: r,
                    pushX: -downVecX * liftPx - rightVecX * outPx,
                    pushY: -downVecY * liftPx - rightVecY * outPx
                )
                addPush(
                    center: toTopLeft(rCorner),
                    radius: r,
                    pushX: -downVecX * liftPx + rightVecX * outPx,
                    pushY: -downVecY * liftPx + rightVecY * outPx
                )
            }
        }

        // --- C. CỌ NẮN TAY THỦ CÔNG (Liquify Strokes -> Top-Left pixels) ---
        let minDim = min(w, h)
        for stroke in settings.liquifyStrokes {
            let center = CGPoint(x: CGFloat(stroke.x) * w, y: (1.0 - CGFloat(stroke.y)) * h)
            let r = max(12.0, minDim * CGFloat(stroke.radius))
            let str = Float(stroke.strength)
            switch stroke.kind {
            case 0: // Đẩy
                addPush(center: center, radius: r, pushX: Float(stroke.dx) * fwImg * str * 0.70, pushY: -Float(stroke.dy) * fhImg * str * 0.70)
            case 1: // Thu
                addRadial(center: center, radius: r, strength: str * 0.28)
            default: // Phồng
                addRadial(center: center, radius: r, strength: -str * 0.28)
            }
        }

        // --- D. Global Safety Clamp & Non-Zero Check ---
        let maxDispX = fwImg * 0.12
        let maxDispY = fhImg * 0.12
        var hasNonZero = false
        for i in 0..<gridCount {
            let dx = max(-maxDispX, min(maxDispX, dispX[i]))
            let dy = max(-maxDispY, min(maxDispY, dispY[i]))
            dispX[i] = dx
            dispY[i] = dy
            if abs(dx) > 0.05 || abs(dy) > 0.05 {
                hasNonZero = true
            }
        }
        guard hasNonZero else { return base }

        // --- E. Pure CPU Multi-Core RGBA8 CGImage Bilinear Warp (100% Upright, Zero Y-Flip!) ---
        guard let warped = applyCPUBilinearWarp(
            base: base,
            extent: extent,
            texW: texW,
            texH: texH,
            dispX: dispX,
            dispY: dispY,
            gridW: gridW,
            gridH: gridH
        ) else {
            return base
        }

        // --- F. GIỮ NỀN AI (Background Preservation) ---
        let preserveRatio = Float(max(0.0, min(1.0, settings.reshapePreserveBg / 100.0)))
        if preserveRatio > 0.02, abs(settings.legStretch) < 0.5, let personMask = subject.personMask {
            let dilate = CIFilter.morphologyMaximum()
            dilate.inputImage = personMask.clampedToExtent()
            dilate.radius = Float(max(5.0, minDim * 0.020))
            let expanded = dilate.outputImage?.cropped(to: extent) ?? personMask

            let blur = CIFilter.gaussianBlur()
            blur.inputImage = expanded.clampedToExtent()
            blur.radius = Float(max(3.5, minDim * 0.014))
            let softMask = blur.outputImage?.cropped(to: extent) ?? expanded

            let protected = CIFilter.blendWithMask()
            protected.inputImage = warped
            protected.backgroundImage = base
            protected.maskImage = softMask

            if let maskedResult = protected.outputImage?.cropped(to: extent) {
                if preserveRatio >= 0.98 { return maskedResult }
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = warped
                mix.targetImage = maskedResult
                mix.time = preserveRatio
                return mix.outputImage ?? maskedResult
            }
        }

        return warped
    }

    private func applyCPUBilinearWarp(
        base: CIImage,
        extent: CGRect,
        texW: Int,
        texH: Int,
        dispX: [Float],
        dispY: [Float],
        gridW: Int,
        gridH: Int
    ) -> CIImage? {
        guard let srcCG = context.createCGImage(base, from: extent) else { return nil }

        let bytesPerRow = texW * 4
        let totalBytes = bytesPerRow * texH
        var srcBytes = [UInt8](repeating: 0, count: totalBytes)
        var dstBytes = [UInt8](repeating: 0, count: totalBytes)

        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue

        let drew = srcBytes.withUnsafeMutableBytes { rawPtr -> Bool in
            guard let ptr = rawPtr.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: texW,
                    height: texH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: cs,
                    bitmapInfo: bitmapInfo
                  ) else { return false }
            ctx.draw(srcCG, in: CGRect(x: 0, y: 0, width: texW, height: texH))
            return true
        }
        guard drew else { return nil }

        let invCellW = Float(gridW - 1) / Float(max(1, texW - 1))
        let invCellH = Float(gridH - 1) / Float(max(1, texH - 1))
        let maxX = Float(texW - 1)
        let maxY = Float(texH - 1)
        let maxGX = gridW - 1
        let maxGY = gridH - 1

        srcBytes.withUnsafeBufferPointer { srcPtr in
            dstBytes.withUnsafeMutableBufferPointer { dstPtr in
                dispX.withUnsafeBufferPointer { dxPtr in
                    dispY.withUnsafeBufferPointer { dyPtr in
                        guard let sBase = srcPtr.baseAddress,
                              let dBase = dstPtr.baseAddress,
                              let dxBase = dxPtr.baseAddress,
                              let dyBase = dyPtr.baseAddress else { return }

                        DispatchQueue.concurrentPerform(iterations: texH) { y in
                            let gyf = Float(y) * invCellH
                            let gy0 = min(maxGY, Int(gyf))
                            let gy1 = min(maxGY, gy0 + 1)
                            let fy = gyf - Float(gy0)
                            let oneMinusFy = 1.0 - fy

                            let gRow0 = gy0 * gridW
                            let gRow1 = gy1 * gridW
                            let dstRowOff = y * bytesPerRow

                            for x in 0..<texW {
                                let gxf = Float(x) * invCellW
                                let gx0 = min(maxGX, Int(gxf))
                                let gx1 = min(maxGX, gx0 + 1)
                                let fx = gxf - Float(gx0)
                                let oneMinusFx = 1.0 - fx

                                let i00 = gRow0 + gx0
                                let i10 = gRow0 + gx1
                                let i01 = gRow1 + gx0
                                let i11 = gRow1 + gx1

                                let d0x = dxBase[i00] * oneMinusFx + dxBase[i10] * fx
                                let d1x = dxBase[i01] * oneMinusFx + dxBase[i11] * fx
                                let dx = d0x * oneMinusFy + d1x * fy

                                let d0y = dyBase[i00] * oneMinusFx + dyBase[i10] * fx
                                let d1y = dyBase[i01] * oneMinusFx + dyBase[i11] * fx
                                let dy = d0y * oneMinusFy + d1y * fy

                                let sx = max(0.0, min(maxX, Float(x) + dx))
                                let sy = max(0.0, min(maxY, Float(y) + dy))

                                let x0 = Int(sx)
                                let y0 = Int(sy)
                                let x1 = min(texW - 1, x0 + 1)
                                let y1 = min(texH - 1, y0 + 1)
                                let tx = sx - Float(x0)
                                let ty = sy - Float(y0)
                                let w00 = (1.0 - tx) * (1.0 - ty)
                                let w10 = tx * (1.0 - ty)
                                let w01 = (1.0 - tx) * ty
                                let w11 = tx * ty

                                let p00 = y0 * bytesPerRow + x0 * 4
                                let p10 = y0 * bytesPerRow + x1 * 4
                                let p01 = y1 * bytesPerRow + x0 * 4
                                let p11 = y1 * bytesPerRow + x1 * 4

                                let outIdx = dstRowOff + x * 4
                                dBase[outIdx]     = UInt8(max(0, min(255, Int(Float(sBase[p00]) * w00 + Float(sBase[p10]) * w10 + Float(sBase[p01]) * w01 + Float(sBase[p11]) * w11 + 0.5))))
                                dBase[outIdx + 1] = UInt8(max(0, min(255, Int(Float(sBase[p00 + 1]) * w00 + Float(sBase[p10 + 1]) * w10 + Float(sBase[p01 + 1]) * w01 + Float(sBase[p11 + 1]) * w11 + 0.5))))
                                dBase[outIdx + 2] = UInt8(max(0, min(255, Int(Float(sBase[p00 + 2]) * w00 + Float(sBase[p10 + 2]) * w10 + Float(sBase[p01 + 2]) * w01 + Float(sBase[p11 + 2]) * w11 + 0.5))))
                                dBase[outIdx + 3] = UInt8(max(0, min(255, Int(Float(sBase[p00 + 3]) * w00 + Float(sBase[p10 + 3]) * w10 + Float(sBase[p01 + 3]) * w01 + Float(sBase[p11 + 3]) * w11 + 0.5))))
                            }
                        }
                    }
                }
            }
        }

        let outCG: CGImage? = dstBytes.withUnsafeMutableBytes { rawPtr in
            guard let ptr = rawPtr.baseAddress,
                  let ctx = CGContext(
                    data: ptr,
                    width: texW,
                    height: texH,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: cs,
                    bitmapInfo: bitmapInfo
                  ) else { return nil }
            return ctx.makeImage()
        }

        guard let finalCG = outCG else { return nil }
        return CIImage(cgImage: finalCG).cropped(to: extent)
    }

    private func applyCropAndRotate(image: UIImage, quarters: Int, flipH: Bool, aspectIndex: Int) -> UIImage {
        guard let cg = image.cgImage else { return image }
        var ci = CIImage(cgImage: cg)

        let q = ((quarters % 4) + 4) % 4
        if q != 0 {
            let angle = -CGFloat(q) * (.pi / 2.0)
            ci = ci.transformed(by: CGAffineTransform(rotationAngle: angle))
            ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
        }
        if flipH {
            ci = ci.transformed(by: CGAffineTransform(scaleX: -1, y: 1))
            ci = ci.transformed(by: CGAffineTransform(translationX: -ci.extent.origin.x, y: -ci.extent.origin.y))
        }

        var cropRect = ci.extent
        let targetRatio: CGFloat?
        switch aspectIndex {
        case 1: targetRatio = 1.0
        case 2: targetRatio = 4.0 / 5.0
        case 3: targetRatio = 3.0 / 2.0
        case 4: targetRatio = 16.0 / 9.0
        default: targetRatio = nil
        }

        if let r = targetRatio {
            let curRatio = cropRect.width / max(1.0, cropRect.height)
            if curRatio > r {
                let newW = cropRect.height * r
                cropRect = CGRect(x: cropRect.midX - newW / 2, y: cropRect.minY, width: newW, height: cropRect.height)
            } else {
                let newH = cropRect.width / r
                cropRect = CGRect(x: cropRect.minX, y: cropRect.midY - newH / 2, width: cropRect.width, height: newH)
            }
        }

        guard let outCG = context.createCGImage(ci, from: cropRect.integral) else { return image }
        return UIImage(cgImage: outCG)
    }

    private func exifOrientation(from orientation: UIImage.Orientation) -> Int32 {
        switch orientation {
        case .up: return 1
        case .down: return 3
        case .left: return 8
        case .right: return 6
        case .upMirrored: return 2
        case .downMirrored: return 4
        case .leftMirrored: return 5
        case .rightMirrored: return 7
        @unknown default: return 1
        }
    }
}
