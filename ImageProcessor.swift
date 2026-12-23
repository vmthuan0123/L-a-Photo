import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import CoreVideo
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

    var mouthLeftCorner: CGPoint? {
        outerLips.min(by: { $0.x < $1.x })
    }
    var mouthRightCorner: CGPoint? {
        outerLips.max(by: { $0.x < $1.x })
    }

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

    /// Spine angle in radians (from hip toward shoulder)
    var torsoAngle: CGFloat {
        if let top = midShoulder, let bot = midHip {
            return atan2(top.y - bot.y, top.x - bot.x)
        }
        return .pi / 2.0
    }

    /// True anatomical waist center (42% up from hips to shoulders)
    var waistCenter: CGPoint? {
        guard let top = midShoulder, let bot = midHip else { return nil }
        return CGPoint(
            x: bot.x + (top.x - bot.x) * 0.42,
            y: bot.y + (top.y - bot.y) * 0.42
        )
    }

    /// True chest center (28% down from shoulders to hips)
    var chestCenter: CGPoint? {
        guard let top = midShoulder, let bot = midHip else { return nil }
        return CGPoint(
            x: top.x + (bot.x - top.x) * 0.28,
            y: top.y + (bot.y - top.y) * 0.28
        )
    }

    /// Approximate body bounding height to sort primary subject first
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
    let coreMLFaceSkinMask: CIImage?        // BiSeNet 19-class neural skin+nose+neck mask (0.0 on hair/eyes/brows/lips/cloth)
    let faceFeatureExclusionMask: CIImage?  // 1.0 on skin, 0.0 on eyes/brows/lips/nostrils
    let adaptiveSkinCubeData: Data?         // Photo-calibrated skin 3D LUT centered on detected face skin
    let faces: [DetectedFaceInfo]
    let bodies: [DetectedBodyPose]
    let sceneCategory: AISceneCategory
    let sceneSummary: String
    let aiEngineLabel: String

    // Convenience accessors for primary subject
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

    // Cache AI analysis per image instance for instant slider response
    private var cachedMaskKey: ObjectIdentifier?
    private var cachedAnalysis: SubjectAnalysisResult?
    private let cacheLock = NSLock()

    private init() {
        self.context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB) as Any
        ])
        self.defaultSkinCubeData = ImageProcessor.buildSkinToneMaskCube(
            dimension: 16,
            centerCb: 105.0,
            centerCr: 152.0,
            cbRadius: 24.0,
            crRadius: 24.0,
            minY: 34.0
        )
    }

    // MARK: - Normalized Zero-Origin CIImage (Eliminates EXIF rotation / offset drift!)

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

                    // Elliptical soft-falloff distance in Cb-Cr chroma plane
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
                    // Reject pure green/blue spills and very gray hair/clothing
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

    // MARK: - High-Precision On-Device Vision AI Analysis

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

        // Render a clean upright CGImage (max 1600px) so Vision has 100% consistent zero-origin upright pixels
        let analysisMaxSide: CGFloat = 1600.0
        let analysisScale = max(ext.width, ext.height) > analysisMaxSide
            ? (analysisMaxSide / max(ext.width, ext.height))
            : 1.0
        let analysisCI = analysisScale < 0.999
            ? oriented.transformed(by: CGAffineTransform(scaleX: analysisScale, y: analysisScale))
            : oriented

        guard let analysisCG = context.createCGImage(analysisCI, from: analysisCI.extent) else {
            return .empty
        }

        // 1. High-accuracy Person Segmentation (.accurate!)
        let segRequest = VNGeneratePersonSegmentationRequest()
        segRequest.qualityLevel = .accurate
        segRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8

        // 2. 76-point Face Landmarks (Revision 3)
        let faceRequest = VNDetectFaceLandmarksRequest()
        faceRequest.revision = VNDetectFaceLandmarksRequestRevision3
        faceRequest.constellation = .constellation76Points

        // 3. Multi-person Human Body Pose
        let poseRequest = VNDetectHumanBodyPoseRequest()

        // 4. Built-in 1,300+ Scene & Environment Classifier
        let classifyRequest = VNClassifyImageRequest()

        let handler = VNImageRequestHandler(cgImage: analysisCG, orientation: .up, options: [:])
        do {
            try handler.perform([segRequest, faceRequest, poseRequest, classifyRequest])
        } catch {
            // Fallback: try without classifyRequest if older OS rejects it
            do {
                try handler.perform([segRequest, faceRequest, poseRequest])
            } catch {
                return .empty
            }
        }

        // --- A. Person Segmentation Mask (mapped 1:1 to full-res `ext`) ---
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

        // --- B. All Detected Faces with 76-Point Landmarks (sorted largest first) ---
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

        // --- C. All Detected Human Body Poses (strict confidence >= 0.30, sorted largest first) ---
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

        // --- C2. Open-Source Core ML Models (RMBG-1.4 Portrait Matte + BiSeNet FaceParsing 19-Class Skin) ---
        let anySubjectDetected = hasPerson || !faces.isEmpty || !bodies.isEmpty
        if anySubjectDetected,
           let rmbgMask = CoreMLModelManager.shared.predictSubjectMatte(from: analysisCG, fullExtent: ext) {
            scaledMask = rmbgMask
            hasPerson = true
        }
        let coreMLFaceSkin = !faces.isEmpty
            ? CoreMLModelManager.shared.predictFaceSkinMask(from: analysisCG, faces: faces, fullExtent: ext)
            : nil

        // --- D. Face Feature Protection Mask (protects eyes, brows, lips from skin smoothing) ---
        let featureExclusionMask = buildFaceFeatureExclusionMask(faces: faces, extent: ext)

        // --- E. Photo-Calibrated Adaptive Skin 3D LUT (sampled from detected face cheeks/forehead) ---
        let adaptiveSkinCube = buildAdaptiveSkinCube(orientedImage: oriented, faces: faces)

        // --- F. Scene & Environment Classification (Vision Classifier + Photometric cues) ---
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

    /// Rasterize a white mask (1.0) with soft black (0.0) holes over eyes, eyebrows, and lips so they remain 100% sharp!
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

        // Fill white (keep skin retouching everywhere by default)
        cgCtx.setFillColor(gray: 1.0, alpha: 1.0)
        cgCtx.fill(CGRect(x: 0, y: 0, width: w, height: h))

        // Draw black over eyes, eyebrows, lips (in CGContext bottom-left coordinates, matching CIImage!)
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
            fillPolygon(face.leftEye, padScale: 1.38)
            fillPolygon(face.rightEye, padScale: 1.38)
            fillPolygon(face.outerLips, padScale: 1.18)
            strokeBand(face.leftEyebrow, width: face.rect.height * 0.065)
            strokeBand(face.rightEyebrow, width: face.rect.height * 0.065)
        }

        guard let maskCG = cgCtx.makeImage() else { return nil }
        let maskCI = CIImage(cgImage: maskCG)
            .transformed(by: CGAffineTransform(
                scaleX: extent.width / CGFloat(w),
                y: extent.height / CGFloat(h)
            ))
            .cropped(to: extent)

        // Soft feather so eye/lip boundaries blend imperceptibly
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = maskCI.clampedToExtent()
        blur.radius = Float(max(2.0, min(extent.width, extent.height) * 0.004))
        return blur.outputImage?.cropped(to: extent) ?? maskCI
    }

    /// Sample true skin color from the detected face's cheeks & forehead to build a lighting-adaptive skin LUT!
    private func buildAdaptiveSkinCube(orientedImage: CIImage, faces: [DetectedFaceInfo]) -> Data? {
        guard let primary = faces.first else { return nil }
        let fr = primary.rect
        let ext = orientedImage.extent

        // Sample 3 reliable skin patches: left cheek, right cheek, forehead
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
                // Sanity-check that sampled patch is within plausible human skin under varied lighting
                if cb >= 68 && cb <= 136 && cr >= 124 && cr <= 186 {
                    cbSamples.append(cb)
                    crSamples.append(cr)
                }
            }
        }

        guard !cbSamples.isEmpty else { return nil }
        let meanCb = cbSamples.reduce(0, +) / Float(cbSamples.count)
        let meanCr = crSamples.reduce(0, +) / Float(crSamples.count)

        // Tighter elliptical radius around this person's real skin chromaticity = dramatically fewer false positives!
        return ImageProcessor.buildSkinToneMaskCube(
            dimension: skinCubeDim,
            centerCb: meanCb,
            centerCr: meanCr,
            cbRadius: 19.0,
            crRadius: 19.0,
            minY: 32.0
        )
    }

    // MARK: - Scene & Lighting Classification (Environment + Subject Photometrics)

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

    // MARK: - AI Tự động chuẩn hóa (Scene + Subject + Face Skin Photometric Engine)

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

        // 1. Measure Overall, Subject, Background, and Face Skin photometrics separately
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

        // Measure face luminance & skin cast if a face is present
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

        // 2. Measure 64-bin luminance histogram for dynamic range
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

        // Reset regional AI before applying fresh scene recipe
        next.aiSubjectExposure = 0.0
        next.aiSubjectContrast = 0.0
        next.aiSubjectTemp = 0.0
        next.aiSubjectSat = 0.0
        next.aiBgExposure = 0.0
        next.aiBgContrast = 0.0
        next.aiBgTemp = 0.0
        next.aiBgSat = 0.0

        // Target luminance prioritizes face -> subject -> overall
        let anchorLuma: Double
        if let fl = faceLuma {
            anchorLuma = fl * 0.55 + subLuma * 0.25 + overallLuma * 0.20
        } else if subject.hasPerson {
            anchorLuma = subLuma * 0.60 + overallLuma * 0.40
        } else {
            anchorLuma = overallLuma
        }

        // Base conservative WB (never over-corrects scene mood!)
        let rbDiff = avgB - avgR
        let gExcess = avgG - (avgR + avgB) * 0.5
        var tempAdj = max(-20.0, min(20.0, rbDiff * 85.0))
        var tintAdj = max(-12.0, min(12.0, gExcess * 65.0))

        // 3. Apply Scene-Specific + Subject-Aware Color Science
        switch subject.sceneCategory {
        case .backlit:
            // Rescue dark subject while keeping bright sky / background rich
            let desired = 0.52
            next.exposure = max(-0.25, min(0.55, (desired - overallLuma) * 1.1))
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
            // NEVER let green foliage trigger heavy magenta tint! Anchor WB on skin/neutral instead.
            let desired = 0.50
            next.exposure = max(-0.45, min(0.65, (desired - anchorLuma) * 1.55))
            next.highlights = p95 > 0.88 ? 0.80 : 0.90
            next.shadows = p05 < 0.12 ? 0.26 : 0.14
            next.contrast = dynamicSpan < 0.62 ? 1.12 : 1.05
            next.clarity = 10.0
            next.dehaze = dynamicSpan < 0.62 ? 14.0 : 5.0
            next.vibrance = 0.16
            next.saturation = 1.00
            // Ignore green-foliage tint bias; only neutralize subtle green bounce on face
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
            // Preserve warm golden sunset mood — do NOT cool it into cyan!
            let desired = 0.49
            next.exposure = max(-0.40, min(0.65, (desired - anchorLuma) * 1.45))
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
                next.aiSubjectTemp = -4.0 // Keep skin clean & luminous against golden light
            }

        case .outdoorBright:
            let desired = 0.50
            next.exposure = max(-0.60, min(0.35, (desired - anchorLuma) * 1.45))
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
            let desired = 0.51
            next.exposure = max(-0.40, min(0.70, (desired - anchorLuma) * 1.60))
            next.highlights = 0.88
            next.shadows = 0.18
            next.contrast = dynamicSpan < 0.65 ? 1.14 : 1.06
            next.clarity = 12.0
            next.dehaze = dynamicSpan < 0.65 ? 16.0 : 6.0
            next.vibrance = 0.20
            next.saturation = 1.03
            next.temperature = max(-10.0, min(18.0, tempAdj * 0.70 + 4.0)) // Slight healthy warmth on overcast skin
            next.tint = max(-8.0, min(8.0, tintAdj * 0.55))

        case .indoorWarm:
            // Gently neutralize heavy tungsten orange on skin while keeping warm cozy ambiance
            let desired = 0.48
            next.exposure = max(-0.35, min(0.75, (desired - anchorLuma) * 1.65))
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
                next.aiSubjectTemp = -8.0 // Cleaner, less yellow skin indoors
                next.aiSubjectExposure = subLuma < 0.45 ? min(18.0, (0.48 - subLuma) * 75.0) : 0.0
            }

        case .indoorNeutral:
            let desired = 0.49
            next.exposure = max(-0.40, min(0.70, (desired - anchorLuma) * 1.60))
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
            let desired = 0.36
            next.exposure = max(-0.15, min(0.85, (desired - anchorLuma) * 1.55))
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
            let desired = 0.53
            next.exposure = max(-0.45, min(0.55, (desired - anchorLuma) * 1.40))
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
            let desired = 0.50
            next.exposure = max(-0.55, min(0.75, (desired - anchorLuma) * 1.60))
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

    // MARK: - Main Render Pipeline

    func render(image: UIImage, settings: ColorSettings, lut: CubeLUTData?) -> (UIImage, SubjectAnalysisResult) {
        guard let oriented = normalizedCIImage(from: image) else {
            return (image, .empty)
        }
        var current = oriented
        let extent = oriented.extent
        let resScale = Float(max(extent.width, extent.height) / 1000.0)

        // MARK: - 1. Chỉnh màu & ánh sáng tổng thể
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

        if abs(settings.highlights - 1.0) > 0.001 || abs(settings.shadows) > 0.001 {
            let filter = CIFilter.highlightShadowAdjust()
            filter.inputImage = current
            filter.highlightAmount = Float(settings.highlights)
            filter.shadowAmount = Float(settings.shadows)
            if let out = filter.outputImage { current = out }
        }

        // Điểm trắng, Điểm đen & Đường cong (Tone Curve)
        if abs(settings.whites) > 0.5 || abs(settings.blacks) > 0.5 ||
           abs(settings.curveHighlights) > 0.5 || abs(settings.curveMidtones) > 0.5 || abs(settings.curveShadows) > 0.5 {
            let curve = CIFilter.toneCurve()
            curve.inputImage = current
            let bShift = CGFloat(settings.blacks / 100.0) * 0.18
            let sShift = CGFloat(settings.curveShadows / 100.0) * 0.18
            let mShift = CGFloat(settings.curveMidtones / 100.0) * 0.18
            let hShift = CGFloat(settings.curveHighlights / 100.0) * 0.18
            let wShift = CGFloat(settings.whites / 100.0) * 0.18

            curve.point0 = CGPoint(x: 0.0, y: max(0.0, min(0.35, 0.0 + bShift)))
            curve.point1 = CGPoint(x: 0.25, y: max(0.05, min(0.55, 0.25 + sShift + bShift * 0.4)))
            curve.point2 = CGPoint(x: 0.50, y: max(0.15, min(0.85, 0.50 + mShift)))
            curve.point3 = CGPoint(x: 0.75, y: max(0.45, min(0.96, 0.75 + hShift + wShift * 0.4)))
            curve.point4 = CGPoint(x: 1.0, y: max(0.65, min(1.0, 1.0 + wShift)))
            if let out = curve.outputImage { current = out }
        }

        // Khử mờ (Dehaze)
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

        // Texture (chi tiết nhỏ) & Clarity (tương phản cục bộ vùng trung)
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

        // Đen trắng (B&W)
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

        // MARK: - 3. AI Theo vùng (Chủ thể vs Hậu cảnh) & AI Chỉnh da Frequency Separation tự nhiên
        let subjectInfo = analyzeSubject(for: image)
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

        // MARK: - 4. Nắn dáng AI chính xác theo xương & 76 điểm mặt + Cọ nắn tay + Giữ nền
        if settings.hasAnyReshapeAdjustment {
            current = applyAIBodyAndFaceReshape(
                base: current,
                extent: extent,
                subject: subjectInfo,
                settings: settings
            )
        }

        // MARK: - 4b. Chi tiết (Nét, Khử nhiễu) & Hiệu ứng (Vignette, Hạt phim)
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

        // Geometric whole-body slim & AI hip-anchored leg stretch
        if settings.reshapeEnabled && (abs(settings.bodySlim) > 0.5 || abs(settings.legStretch) > 0.5) {
            // Auto-anchor leg stretch split line to the AI-detected hip/pelvis Y if available!
            var smartLegSplit = settings.legLinePosition
            if let primaryBody = subjectInfo.bodies.first,
               let hipPt = primaryBody.midHip,
               extent.height > 10 {
                // Convert CIImage bottom-left Y to UIKit top-left ratio
                let hipTopRatio = Double(1.0 - (hipPt.y / extent.height))
                if hipTopRatio >= 0.30 && hipTopRatio <= 0.85 {
                    smartLegSplit = hipTopRatio
                }
            }
            finalImage = applyGeometricBodyReshape(
                image: finalImage,
                bodySlim: settings.bodySlim / 100.0,
                legStretch: settings.legStretch / 100.0,
                legLinePosition: smartLegSplit
            )
        }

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
        softMaskFilter.radius = max(1.8, resScale * 3.8)
        let subjectMask = softMaskFilter.outputImage?.cropped(to: extent) ?? personMask

        // 1. Chủ thể (AI Subject)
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

        // 2. Hậu cảnh / Nền (AI Background)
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

    // MARK: - True Frequency Separation AI Skin Retouching (Natural, Luminous, Pore-Preserving!)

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

        // 1. Extract High-Frequency Real Pore/Micro-Texture Layer BEFORE smoothing!
        //    In extendedSRGB float space: highFreq = base - gaussianBlur(base, poreRadius)
        let poreRadius = max(1.1, resScale * 1.8)
        let poreBlur = CIFilter.gaussianBlur()
        poreBlur.inputImage = base.clampedToExtent()
        poreBlur.radius = poreRadius
        let lowForPore = poreBlur.outputImage?.cropped(to: extent)

        var highFreqTexture: CIImage? = nil
        if let lowBase = lowForPore {
            let negMatrix = CIFilter.colorMatrix()
            negMatrix.inputImage = lowBase
            negMatrix.rVector = CIVector(x: -1, y: 0, z: 0, w: 0)
            negMatrix.gVector = CIVector(x: 0, y: -1, z: 0, w: 0)
            negMatrix.bVector = CIVector(x: 0, y: 0, z: -1, w: 0)
            negMatrix.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
            if let negLow = negMatrix.outputImage {
                let addDiff = CIFilter.additionCompositing()
                addDiff.inputImage = base
                addDiff.backgroundImage = negLow
                highFreqTexture = addDiff.outputImage?.cropped(to: extent)
            }
        }

        // 2. Edge-Preserving Low-Frequency Smoothing (removes blemishes & uneven blotches without waxy plastic edges)
        let midAmount = max(0.0, min(1.0, Float((settings.skinSmooth * 0.80 + max(0, settings.skinMidBand) * 0.70) / 100.0)))
        if midAmount > 0.01 {
            // Edge-preserving noise reduction first to keep jawline/nose bridge/clothing edges crisp
            let edgeNR = CIFilter.noiseReduction()
            edgeNR.inputImage = skin
            edgeNR.noiseLevel = 0.02 + midAmount * 0.055
            edgeNR.sharpness = 0.35
            let nrOut = edgeNR.outputImage ?? skin

            let blurMid = CIFilter.gaussianBlur()
            blurMid.inputImage = nrOut.clampedToExtent()
            blurMid.radius = max(1.6, resScale * (2.6 + midAmount * 5.8))
            if let blurredMid = blurMid.outputImage?.cropped(to: extent) {
                let mixMid = CIFilter.dissolveTransition()
                mixMid.inputImage = nrOut
                mixMid.targetImage = blurredMid
                mixMid.time = min(0.72, midAmount * 0.62)
                if let out = mixMid.outputImage { skin = out }
            }
        }

        // 3. Coarse-band color/luminance evening (evens patchy redness & uneven shadow transitions)
        let coarseAmount = max(0.0, min(1.0, Float((settings.skinEvenness * 0.65 + max(0, settings.skinCoarseBand) * 0.70) / 100.0)))
        if coarseAmount > 0.01 {
            let blurCoarse = CIFilter.gaussianBlur()
            blurCoarse.inputImage = skin.clampedToExtent()
            blurCoarse.radius = max(4.5, resScale * (9.0 + coarseAmount * 13.0))
            if let blurredCoarse = blurCoarse.outputImage?.cropped(to: extent) {
                let mixCoarse = CIFilter.dissolveTransition()
                mixCoarse.inputImage = skin
                mixCoarse.targetImage = blurredCoarse
                mixCoarse.time = min(0.42, coarseAmount * 0.36)
                if let out = mixCoarse.outputImage { skin = out }
            }
        }

        // 4. Re-inject Real High-Frequency Skin Pores & Micro-Texture!
        //    Default (skinFineDetail == 0) restores ~68% natural pores when smoothing is active -> looks 100% real, never plastic!
        if (midAmount > 0.01 || coarseAmount > 0.01 || abs(settings.skinFineDetail) > 1.0),
           let hf = highFreqTexture {
            let fineNorm = Float(settings.skinFineDetail / 100.0) // -1 ... +1
            let baseRetention: Float = (midAmount > 0.01 || coarseAmount > 0.01) ? 0.68 : 0.0
            let textureGain = max(0.0, min(1.35, baseRetention + fineNorm * 0.55))
            if textureGain > 0.02 {
                let scaleHF = CIFilter.colorMatrix()
                scaleHF.inputImage = hf
                scaleHF.rVector = CIVector(x: CGFloat(textureGain), y: 0, z: 0, w: 0)
                scaleHF.gVector = CIVector(x: 0, y: CGFloat(textureGain), z: 0, w: 0)
                scaleHF.bVector = CIVector(x: 0, y: 0, z: CGFloat(textureGain), w: 0)
                scaleHF.aVector = CIVector(x: 0, y: 0, z: 0, w: 0)
                if let scaledHF = scaleHF.outputImage {
                    let recombine = CIFilter.additionCompositing()
                    recombine.inputImage = scaledHF
                    recombine.backgroundImage = skin
                    if let out = recombine.outputImage?.cropped(to: extent) {
                        skin = out
                    }
                }
            }
        }

        // 5. Luminous, Clear Natural Tone ("Da trong tự nhiên") via soft midtone lift (protects highlights!)
        let brightShift = Float(settings.skinBrighten / 100.0)
        if abs(brightShift) > 0.01 {
            let curve = CIFilter.toneCurve()
            curve.inputImage = skin
            let lift = CGFloat(brightShift) * 0.11
            curve.point0 = CGPoint(x: 0.0, y: 0.0)
            curve.point1 = CGPoint(x: 0.25, y: max(0.08, min(0.42, 0.25 + lift * 0.75)))
            curve.point2 = CGPoint(x: 0.50, y: max(0.28, min(0.72, 0.50 + lift)))
            curve.point3 = CGPoint(x: 0.75, y: max(0.58, min(0.92, 0.75 + lift * 0.65)))
            curve.point4 = CGPoint(x: 1.0, y: 1.0)
            if let out = curve.outputImage { skin = out }
        }

        let skinContrastVal = 1.0 + Float(settings.skinContrast / 100.0) * 0.28
        let skinSatVal = 1.0 + Float(settings.skinSaturation / 100.0) * 0.35
        if abs(skinContrastVal - 1.0) > 0.01 || abs(skinSatVal - 1.0) > 0.01 {
            let cc = CIFilter.colorControls()
            cc.inputImage = skin
            cc.contrast = max(0.65, min(1.40, skinContrastVal))
            cc.saturation = max(0.50, min(1.50, skinSatVal))
            if let out = cc.outputImage { skin = out }
        }

        // 6. Sắc da tự nhiên (Hồng đào <-> Ấm mật ong)
        if abs(settings.skinToneShift) > 1.0 {
            let shift = Float(settings.skinToneShift / 100.0)
            let tone = CIFilter.temperatureAndTint()
            tone.inputImage = skin
            tone.neutral = CIVector(x: 6500, y: 0)
            tone.targetNeutral = CIVector(
                x: 6500 + CGFloat(shift * 720.0),
                y: CGFloat(-shift * 20.0)
            )
            if let out = tone.outputImage { skin = out }
        }

        // 7. Giảm quầng thâm / Vùng tối da & Giảm bóng dầu / Vùng sáng da
        let shadowLift = Float((settings.skinDarkCircles * 0.70 + settings.skinShadows * 0.60) / 100.0)
        let highlightControl = 1.0 - Float((settings.skinReduceShine * 0.55 - settings.skinHighlights * 0.40) / 100.0)
        if abs(shadowLift) > 0.01 || abs(highlightControl - 1.0) > 0.01 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = skin
            hs.shadowAmount = max(-0.75, min(0.90, shadowLift))
            hs.highlightAmount = max(0.40, min(1.0, highlightControl))
            if let out = hs.outputImage { skin = out }
        }

        // 8. Glow da nhẹ tự nhiên
        if settings.skinGlow > 1.0 {
            let bloom = CIFilter.bloom()
            bloom.inputImage = skin.clampedToExtent()
            bloom.radius = max(3.0, resScale * 7.0)
            bloom.intensity = Float(settings.skinGlow / 100.0) * 0.40
            if let bloomed = bloom.outputImage?.cropped(to: extent) {
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = skin
                mix.targetImage = bloomed
                mix.time = Float(settings.skinGlow / 100.0) * 0.42
                if let out = mix.outputImage { skin = out }
            }
        }

        // 9. Triple-Precision Skin Mask:
        //    [Accurate Person Mask] × [Photo-Calibrated Adaptive Skin LUT] × [Eye/Brow/Lip Protection Mask]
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

        // Protect eyes, eyelashes, eyebrows, and lips from any smoothing!
        if let featureProtect = subject.faceFeatureExclusionMask {
            let multFeat = CIFilter.multiplyCompositing()
            multFeat.inputImage = combinedMask
            multFeat.backgroundImage = featureProtect
            if let protectedMask = multFeat.outputImage?.cropped(to: extent) {
                combinedMask = protectedMask
            }
        }

        // Fuse BiSeNet Core ML 19-class neural skin mask (pixel-exact face + nose + neck, zero hair/eyes/lips/clothes!)
        if let neuralFaceSkin = subject.coreMLFaceSkinMask {
            let lighten = CIFilter.lightenBlendMode()
            lighten.inputImage = neuralFaceSkin
            lighten.backgroundImage = combinedMask
            if let fused = lighten.outputImage?.cropped(to: extent) {
                combinedMask = fused
            }
        }

        let featherRadius = max(1.0, resScale * Float(settings.skinMaskFeather / 100.0) * 4.5)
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

    // MARK: - Anatomically Accurate AI Body & Face Reshape (Directional Bone-Aligned Warps)

    private func applyBump(
        to image: CIImage,
        extent: CGRect,
        center: CGPoint,
        radius: CGFloat,
        scale: Float
    ) -> CIImage {
        guard abs(scale) > 0.004, radius > 6 else { return image }
        let bump = CIFilter.bumpDistortion()
        bump.inputImage = image.clampedToExtent()
        bump.center = center
        bump.radius = Float(radius)
        bump.scale = max(-0.65, min(0.65, scale))
        return bump.outputImage?.cropped(to: extent) ?? image
    }

    /// Directional linear pinch/bloat along `angle` (in radians) — pinches perpendicular to a limb or spine without squashing length!
    private func applyLinearBump(
        to image: CIImage,
        extent: CGRect,
        center: CGPoint,
        radius: CGFloat,
        angle: CGFloat,
        scale: Float
    ) -> CIImage {
        guard abs(scale) > 0.004, radius > 6 else { return image }
        guard let filter = CIFilter(name: "CIBumpDistortionLinear", parameters: [
            kCIInputImageKey: image.clampedToExtent(),
            kCIInputCenterKey: CIVector(cgPoint: center),
            kCIInputRadiusKey: Float(radius),
            kCIInputAngleKey: Float(angle),
            kCIInputScaleKey: max(-0.65, min(0.65, scale))
        ]) else {
            return applyBump(to: image, extent: extent, center: center, radius: radius, scale: scale)
        }
        return filter.outputImage?.cropped(to: extent) ?? image
    }

    private func applyAIBodyAndFaceReshape(
        base: CIImage,
        extent: CGRect,
        subject: SubjectAnalysisResult,
        settings: ColorSettings
    ) -> CIImage {
        var warped = base
        let minDim = min(extent.width, extent.height)

        // --- A. NẮN DÁNG AI (Chính xác từng người, từng khớp xương, bán kính tỷ lệ cơ thể thật!) ---
        for body in subject.bodies {
            let j = body.joints
            let shW = body.shoulderWidth ?? (body.hipWidth.map { $0 * 1.25 }) ?? (body.torsoHeight.map { $0 * 0.65 }) ?? (minDim * 0.22)
            let hipW = body.hipWidth ?? (shW * 0.85)
            let spineAngle = body.torsoAngle
            let crossSpineAngle = spineAngle + (.pi / 2.0) // Perpendicular to spine (horizontal width axis)

            // 1. Vai (Shoulders — directional pinch along shoulder axis)
            if abs(settings.bodyShoulder) > 0.5, let lSh = j["leftShoulder"], let rSh = j["rightShoulder"] {
                let s = Float(-settings.bodyShoulder / 100.0) * 0.26
                let shAngle = atan2(rSh.y - lSh.y, rSh.x - lSh.x)
                let r = shW * 0.36
                warped = applyLinearBump(to: warped, extent: extent, center: lSh, radius: r, angle: shAngle, scale: s)
                warped = applyLinearBump(to: warped, extent: extent, center: rSh, radius: r, angle: shAngle, scale: s)
            }

            // 2. Ngực (Chest — anchored at true anatomical chest center)
            if abs(settings.bodyChest) > 0.5, let chestCenter = body.chestCenter {
                let s = Float(settings.bodyChest / 100.0) * 0.24
                let r = shW * 0.44
                warped = applyBump(to: warped, extent: extent, center: chestCenter, radius: r, scale: s)
            }

            // 3. Eo (Waist — directional horizontal pinch perpendicular to spine! Does NOT squash height or elbows)
            if abs(settings.waistSlim) > 0.5, let waistCenter = body.waistCenter {
                let s = Float(-settings.waistSlim / 100.0) * 0.36
                let r = max(shW, hipW) * 0.62
                warped = applyLinearBump(to: warped, extent: extent, center: waistCenter, radius: r, angle: crossSpineAngle, scale: s)
            }

            // 4. Hông (Hips — directional horizontal expand/contract at detected hip joints)
            if abs(settings.bodyHips) > 0.5, let lHip = j["leftHip"], let rHip = j["rightHip"] {
                let s = Float(settings.bodyHips / 100.0) * 0.28
                let r = hipW * 0.54
                warped = applyLinearBump(to: warped, extent: extent, center: lHip, radius: r, angle: crossSpineAngle, scale: s)
                warped = applyLinearBump(to: warped, extent: extent, center: rHip, radius: r, angle: crossSpineAngle, scale: s)
            }

            // 5. Bắp tay (Arms — strictly perpendicular to each upper-arm bone shoulder->elbow!)
            if abs(settings.bodyArms) > 0.5 {
                let s = Float(-settings.bodyArms / 100.0) * 0.30
                if let lSh = j["leftShoulder"], let lEl = j["leftElbow"] {
                    let len = hypot(lEl.x - lSh.x, lEl.y - lSh.y)
                    if len > 12 {
                        let pt = CGPoint(x: lSh.x + (lEl.x - lSh.x) * 0.45, y: lSh.y + (lEl.y - lSh.y) * 0.45)
                        let perpAngle = atan2(lEl.y - lSh.y, lEl.x - lSh.x) + (.pi / 2.0)
                        let r = min(len * 0.34, shW * 0.30)
                        warped = applyLinearBump(to: warped, extent: extent, center: pt, radius: r, angle: perpAngle, scale: s)
                    }
                }
                if let rSh = j["rightShoulder"], let rEl = j["rightElbow"] {
                    let len = hypot(rEl.x - rSh.x, rEl.y - rSh.y)
                    if len > 12 {
                        let pt = CGPoint(x: rSh.x + (rEl.x - rSh.x) * 0.45, y: rSh.y + (rEl.y - rSh.y) * 0.45)
                        let perpAngle = atan2(rEl.y - rSh.y, rEl.x - rSh.x) + (.pi / 2.0)
                        let r = min(len * 0.34, shW * 0.30)
                        warped = applyLinearBump(to: warped, extent: extent, center: pt, radius: r, angle: perpAngle, scale: s)
                    }
                }
            }

            // 6. Đùi (Thighs — strictly perpendicular to each thigh bone hip->knee! Zero distortion on half-body shots)
            if abs(settings.bodyThighs) > 0.5 {
                let s = Float(-settings.bodyThighs / 100.0) * 0.30
                if let lh = j["leftHip"], let lk = j["leftKnee"] {
                    let len = hypot(lk.x - lh.x, lk.y - lh.y)
                    if len > 16 {
                        let pt = CGPoint(x: lh.x + (lk.x - lh.x) * 0.45, y: lh.y + (lk.y - lh.y) * 0.45)
                        let perpAngle = atan2(lk.y - lh.y, lk.x - lh.x) + (.pi / 2.0)
                        let r = min(len * 0.34, hipW * 0.50)
                        warped = applyLinearBump(to: warped, extent: extent, center: pt, radius: r, angle: perpAngle, scale: s)
                    }
                }
                if let rh = j["rightHip"], let rk = j["rightKnee"] {
                    let len = hypot(rk.x - rh.x, rk.y - rh.y)
                    if len > 16 {
                        let pt = CGPoint(x: rh.x + (rk.x - rh.x) * 0.45, y: rh.y + (rk.y - rh.y) * 0.45)
                        let perpAngle = atan2(rk.y - rh.y, rk.x - rh.x) + (.pi / 2.0)
                        let r = min(len * 0.34, hipW * 0.50)
                        warped = applyLinearBump(to: warped, extent: extent, center: pt, radius: r, angle: perpAngle, scale: s)
                    }
                }
            }

            // 7. Bắp chân (Calves — strictly perpendicular to each shin bone knee->ankle!)
            if abs(settings.bodyCalves) > 0.5 {
                let s = Float(-settings.bodyCalves / 100.0) * 0.28
                if let lk = j["leftKnee"], let la = j["leftAnkle"] {
                    let len = hypot(la.x - lk.x, la.y - lk.y)
                    if len > 14 {
                        let pt = CGPoint(x: lk.x + (la.x - lk.x) * 0.38, y: lk.y + (la.y - lk.y) * 0.38)
                        let perpAngle = atan2(la.y - lk.y, la.x - lk.x) + (.pi / 2.0)
                        let r = min(len * 0.28, hipW * 0.36)
                        warped = applyLinearBump(to: warped, extent: extent, center: pt, radius: r, angle: perpAngle, scale: s)
                    }
                }
                if let rk = j["rightKnee"], let ra = j["rightAnkle"] {
                    let len = hypot(ra.x - rk.x, ra.y - rk.y)
                    if len > 14 {
                        let pt = CGPoint(x: rk.x + (ra.x - rk.x) * 0.38, y: rk.y + (ra.y - rk.y) * 0.38)
                        let perpAngle = atan2(ra.y - rk.y, ra.x - rk.x) + (.pi / 2.0)
                        let r = min(len * 0.28, hipW * 0.36)
                        warped = applyLinearBump(to: warped, extent: extent, center: pt, radius: r, angle: perpAngle, scale: s)
                    }
                }
            }
        }

        // --- B. NẮN MẶT & THU NHỎ ĐẦU AI (76 điểm mốc thật cho từng khuôn mặt, tự xoay theo độ nghiêng đầu) ---
        for face in subject.faces {
            let fr = face.rect
            let fw = fr.width
            let fh = fr.height
            let roll = face.rollAngle
            let contour = face.contour

            // 8. Thu nhỏ đầu (Head Shrink)
            if abs(settings.headShrink) > 0.5 {
                let headCenter = CGPoint(x: fr.midX, y: fr.midY + fh * 0.14)
                let headRadius = max(fw, fh) * 0.96
                warped = applyBump(
                    to: warped,
                    extent: extent,
                    center: headCenter,
                    radius: headRadius,
                    scale: Float(-settings.headShrink / 100.0) * 0.22
                )
            }

            // Thon mặt (Cheek slimming using exact left/right cheek contour points)
            if abs(settings.faceSlim) > 0.5 {
                let s = Float(-settings.faceSlim / 100.0) * 0.26
                let lCheek = contour.count >= 15 ? contour[2] : CGPoint(x: fr.minX + fw * 0.14, y: fr.minY + fh * 0.44)
                let rCheek = contour.count >= 15 ? contour[contour.count - 3] : CGPoint(x: fr.maxX - fw * 0.14, y: fr.minY + fh * 0.44)
                warped = applyLinearBump(to: warped, extent: extent, center: lCheek, radius: fw * 0.42, angle: roll, scale: s)
                warped = applyLinearBump(to: warped, extent: extent, center: rCheek, radius: fw * 0.42, angle: roll, scale: s)
            }

            // Hàm (Jaw slimming using exact mandibular jaw contour points)
            if abs(settings.faceJaw) > 0.5 {
                let s = Float(-settings.faceJaw / 100.0) * 0.28
                let lJaw = contour.count >= 15 ? contour[4] : CGPoint(x: fr.minX + fw * 0.22, y: fr.minY + fh * 0.22)
                let rJaw = contour.count >= 15 ? contour[contour.count - 5] : CGPoint(x: fr.maxX - fw * 0.22, y: fr.minY + fh * 0.22)
                warped = applyLinearBump(to: warped, extent: extent, center: lJaw, radius: fw * 0.36, angle: roll, scale: s)
                warped = applyLinearBump(to: warped, extent: extent, center: rJaw, radius: fw * 0.36, angle: roll, scale: s)
            }

            // Cằm (Chin tip using exact center contour point)
            if abs(settings.faceChin) > 0.5 {
                let s = Float(settings.faceChin / 100.0) * 0.24
                let chinPt = contour.count >= 9 ? contour[contour.count / 2] : CGPoint(x: fr.midX, y: fr.minY + fh * 0.08)
                warped = applyLinearBump(to: warped, extent: extent, center: chinPt, radius: fw * 0.34, angle: roll + (.pi / 2.0), scale: s)
            }

            // Trán (Forehead)
            if abs(settings.faceForehead) > 0.5 {
                let s = Float(-settings.faceForehead / 100.0) * 0.22
                let fhPt = CGPoint(x: fr.midX, y: fr.maxY - fh * 0.06)
                warped = applyLinearBump(to: warped, extent: extent, center: fhPt, radius: fw * 0.48, angle: roll + (.pi / 2.0), scale: s)
            }

            // Mắt to (Big Eyes — centered on exact eye polygons)
            if abs(settings.faceBigEyes) > 0.5 {
                let s = Float(settings.faceBigEyes / 100.0) * 0.30
                let r = max(fw * 0.16, face.eyeDistance * 0.42)
                if let lEye = face.leftEyeCenter {
                    warped = applyBump(to: warped, extent: extent, center: lEye, radius: r, scale: s)
                }
                if let rEye = face.rightEyeCenter {
                    warped = applyBump(to: warped, extent: extent, center: rEye, radius: r, scale: s)
                }
            }

            // Thon mũi (Slim Nose — horizontal pinch across exact nose wings)
            if abs(settings.faceSlimNose) > 0.5, let nosePt = face.noseCenter {
                let s = Float(-settings.faceSlimNose / 100.0) * 0.30
                warped = applyLinearBump(to: warped, extent: extent, center: nosePt, radius: fw * 0.22, angle: roll, scale: s)
            }

            // Miệng (Mouth size)
            if abs(settings.faceMouth) > 0.5, let mouthPt = face.mouthCenter {
                let s = Float(settings.faceMouth / 100.0) * 0.26
                warped = applyBump(to: warped, extent: extent, center: mouthPt, radius: fw * 0.25, scale: s)
            }

            // Nụ cười (Smile — lifts exact left & right outer lip corners!)
            if abs(settings.faceSmile) > 0.5 {
                let s = Float(settings.faceSmile / 100.0) * 0.22
                let r = fw * 0.16
                if let lCorner = face.mouthLeftCorner, let rCorner = face.mouthRightCorner {
                    warped = applyBump(
                        to: warped,
                        extent: extent,
                        center: CGPoint(x: lCorner.x, y: lCorner.y + fh * 0.045),
                        radius: r,
                        scale: s
                    )
                    warped = applyBump(
                        to: warped,
                        extent: extent,
                        center: CGPoint(x: rCorner.x, y: rCorner.y + fh * 0.045),
                        radius: r,
                        scale: s
                    )
                }
            }
        }

        // --- C. CỌ NẮN TAY THỦ CÔNG (Liquify Strokes) ---
        for stroke in settings.liquifyStrokes {
            let cx = extent.minX + CGFloat(stroke.x) * extent.width
            let cy = extent.minY + CGFloat(stroke.y) * extent.height
            let r = max(12.0, minDim * CGFloat(stroke.radius))
            let str = Float(stroke.strength)

            switch stroke.kind {
            case 0: // Đẩy (Push along drag vector)
                let tx = cx + CGFloat(stroke.dx) * extent.width
                let ty = cy + CGFloat(stroke.dy) * extent.height
                warped = applyBump(to: warped, extent: extent, center: CGPoint(x: cx, y: cy), radius: r, scale: -str * 0.30)
                warped = applyBump(to: warped, extent: extent, center: CGPoint(x: tx, y: ty), radius: r, scale: str * 0.30)
            case 1: // Thu (Pinch)
                warped = applyBump(to: warped, extent: extent, center: CGPoint(x: cx, y: cy), radius: r, scale: -str * 0.36)
            default: // Phồng (Bloat)
                warped = applyBump(to: warped, extent: extent, center: CGPoint(x: cx, y: cy), radius: r, scale: str * 0.36)
            }
        }

        // --- D. GIỮ NỀN AI (Background Preservation using accurate dilated Vision Person Mask) ---
        let preserveRatio = Float(max(0.0, min(1.0, settings.reshapePreserveBg / 100.0)))
        if preserveRatio > 0.02, let personMask = subject.personMask {
            let dilate = CIFilter.morphologyMaximum()
            dilate.inputImage = personMask.clampedToExtent()
            dilate.radius = Float(max(5.0, minDim * 0.022))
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
                if preserveRatio >= 0.98 {
                    return maskedResult
                }
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = warped
                mix.targetImage = maskedResult
                mix.time = preserveRatio
                return mix.outputImage ?? maskedResult
            }
        }

        return warped
    }

    private func applyGeometricBodyReshape(
        image: UIImage,
        bodySlim: Double,
        legStretch: Double,
        legLinePosition: Double
    ) -> UIImage {
        guard let cg = image.cgImage else { return image }
        let origW = CGFloat(cg.width)
        let origH = CGFloat(cg.height)

        let widthFactor = CGFloat(1.0 - bodySlim * 0.12)
        let newW = max(1, (origW * widthFactor).rounded())

        let splitRatio = CGFloat(max(0.30, min(0.85, legLinePosition)))
        let splitY = (origH * splitRatio).rounded()
        let topH = splitY
        let origBottomH = origH - splitY
        let stretchedBottomH = (origBottomH * CGFloat(1.0 + legStretch * 0.24)).rounded()
        let newH = max(1, topH + stretchedBottomH)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: newW, height: newH), format: format)

        return renderer.image { _ in
            if let topCG = cg.cropping(to: CGRect(x: 0, y: 0, width: origW, height: topH)) {
                UIImage(cgImage: topCG).draw(in: CGRect(x: 0, y: 0, width: newW, height: topH))
            }
            if origBottomH > 0,
               let bottomCG = cg.cropping(to: CGRect(x: 0, y: splitY, width: origW, height: origBottomH)) {
                UIImage(cgImage: bottomCG).draw(in: CGRect(x: 0, y: topH, width: newW, height: stretchedBottomH))
            }
        }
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
