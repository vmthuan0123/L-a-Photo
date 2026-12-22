import CoreVideo
import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit
import Vision

struct SubjectAnalysisResult {
    let hasPerson: Bool
    let hasFace: Bool
    let personMask: CIImage?
}

final class ImageProcessor {
    static let shared = ImageProcessor()
    private let context: CIContext
    private let skinCubeData: Data
    private let skinCubeDim: Int = 16

    // Cache AI person segmentation mask per image instance for fast slider response
    private var cachedMaskKey: ObjectIdentifier?
    private var cachedAnalysis: SubjectAnalysisResult?
    private let cacheLock = NSLock()

    private init() {
        self.context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB) as Any
        ])
        self.skinCubeData = ImageProcessor.buildSkinToneMaskCube(dimension: 16)
    }

    // Build a 3D LUT cube that outputs white (1,1,1,1) for skin-tone pixels (YCbCr range) and black (0,0,0,1) for non-skin
    private static func buildSkinToneMaskCube(dimension: Int) -> Data {
        var values: [Float] = []
        values.reserveCapacity(dimension * dimension * dimension * 4)

        for bIdx in 0..<dimension {
            let b = Float(bIdx) / Float(dimension - 1)
            for gIdx in 0..<dimension {
                let g = Float(gIdx) / Float(dimension - 1)
                for rIdx in 0..<dimension {
                    let r = Float(rIdx) / Float(dimension - 1)

                    // Standard BT.601 YCbCr skin-tone detection (0...255 scale)
                    let r255 = r * 255.0
                    let g255 = g * 255.0
                    let b255 = b * 255.0
                    let y  =  0.299 * r255 + 0.587 * g255 + 0.114 * b255
                    let cb = 128.0 - 0.168736 * r255 - 0.331264 * g255 + 0.5 * b255
                    let cr = 128.0 + 0.5 * r255 - 0.418688 * g255 - 0.081312 * b255

                    // Smooth soft-edge distance to skin gamut (Cb: 77...127, Cr: 131...178, Y > 35)
                    let cbScore = smoothRange(cb, low: 74, high: 128, edge: 10)
                    let crScore = smoothRange(cr, low: 130, high: 180, edge: 10)
                    let yScore  = smoothRange(y,  low: 32, high: 250, edge: 18)
                    let rgScore: Float = (r255 > g255 - 8.0 && r255 > b255) ? 1.0 : 0.0

                    let maskVal = max(0.0, min(1.0, cbScore * crScore * yScore * rgScore))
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

    func analyzeSubject(for image: UIImage) -> SubjectAnalysisResult {
        let key = ObjectIdentifier(image)
        cacheLock.lock()
        if cachedMaskKey == key, let existing = cachedAnalysis {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        guard let baseCI = CIImage(image: image) else {
            return SubjectAnalysisResult(hasPerson: false, hasFace: false, personMask: nil)
        }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: image.imageOrientation))

        let segRequest = VNGeneratePersonSegmentationRequest()
        segRequest.qualityLevel = .balanced
        segRequest.outputPixelFormat = kCVPixelFormatType_OneComponent8

        let faceRequest = VNDetectFaceRectanglesRequest()

        let handler = VNImageRequestHandler(ciImage: oriented, options: [:])
        do {
            try handler.perform([segRequest, faceRequest])
        } catch {
            let empty = SubjectAnalysisResult(hasPerson: false, hasFace: false, personMask: nil)
            return empty
        }

        let hasFace = !(faceRequest.results?.isEmpty ?? true)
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
                context.render(maxImg, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                if pixel[0] > 40 {
                    hasPerson = true
                    let sx = oriented.extent.width / rawMask.extent.width
                    let sy = oriented.extent.height / rawMask.extent.height
                    scaledMask = rawMask
                        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                        .cropped(to: oriented.extent)
                }
            }
        }

        let result = SubjectAnalysisResult(hasPerson: hasPerson || hasFace, hasFace: hasFace, personMask: scaledMask)
        cacheLock.lock()
        cachedMaskKey = key
        cachedAnalysis = result
        cacheLock.unlock()
        return result
    }

    func render(image: UIImage, settings: ColorSettings, lut: CubeLUTData?) -> (UIImage, SubjectAnalysisResult) {
        guard let baseCI = CIImage(image: image) else {
            return (image, SubjectAnalysisResult(hasPerson: false, hasFace: false, personMask: nil))
        }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: image.imageOrientation))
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

        // MARK: - 3. AI Chỉnh da 3 dải tần số (CHỈ tác động lên vùng da của chủ thể, giữ nguyên 100% nền)
        let subjectInfo = analyzeSubject(for: image)
        if settings.hasAnySkinAdjustment, let personMask = subjectInfo.personMask {
            current = applyAISubjectSkinRetouch(
                base: current,
                extent: extent,
                resScale: resScale,
                personMask: personMask,
                settings: settings
            )
        }

        // MARK: - 4. Chỉnh dáng (Thon eo, Nhỏ mặt)
        if settings.waistSlim > 0.01 {
            let bump = CIFilter.bumpDistortion()
            bump.inputImage = current.clampedToExtent()
            let ciY = extent.minY + extent.height * CGFloat(1.0 - settings.waistPosition)
            bump.center = CGPoint(x: extent.midX, y: ciY)
            bump.radius = Float(min(extent.width, extent.height) * 0.36)
            bump.scale = Float(-settings.waistSlim * 0.28)
            if let out = bump.outputImage?.cropped(to: extent) {
                current = out
            }
        }

        if settings.faceSlim > 0.01 {
            let pinch = CIFilter.bumpDistortion()
            pinch.inputImage = current.clampedToExtent()
            let ciY = extent.minY + extent.height * 0.74
            pinch.center = CGPoint(x: extent.midX, y: ciY)
            pinch.radius = Float(min(extent.width, extent.height) * 0.24)
            pinch.scale = Float(-settings.faceSlim * 0.22)
            if let out = pinch.outputImage?.cropped(to: extent) {
                current = out
            }
        }

        guard let cgImage = context.createCGImage(current, from: extent) else {
            return (image, subjectInfo)
        }
        var finalImage = UIImage(cgImage: cgImage)

        if settings.bodySlim > 0.01 || settings.legStretch > 0.01 {
            finalImage = applyGeometricBodyReshape(
                image: finalImage,
                bodySlim: settings.bodySlim,
                legStretch: settings.legStretch,
                legLinePosition: settings.legLinePosition
            )
        }

        return (finalImage, subjectInfo)
    }


    // Fast GPU-only render for Live View Monitor (skips Vision AI & body warp to keep high FPS)
    func renderFastLiveView(image: UIImage, settings: ColorSettings, lut: CubeLUTData?) -> UIImage {
        guard let baseCI = CIImage(image: image) else { return image }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: image.imageOrientation))
        var current = oriented
        let extent = oriented.extent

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

        guard let cgImage = context.createCGImage(current, from: extent) else {
            return image
        }
        return UIImage(cgImage: cgImage)
    }

    private func applyAISubjectSkinRetouch(
        base: CIImage,
        extent: CGRect,
        resScale: Float,
        personMask: CIImage,
        settings: ColorSettings
    ) -> CIImage {
        let master = Float(max(0.0, min(1.0, settings.skinMasterLevel / 100.0)))
        var skin = base

        // A. Làm mịn 3 dải tần số (resolution-scaled so it visibly works on 24MP X-T2 photos!)
        // 1. Dải giữa (mụn, sần) + Làm mịn da tổng
        let midAmount = max(0.0, min(1.0, Float((settings.skinSmooth * 0.85 + max(0, settings.skinMidBand) * 0.75) / 100.0)))
        if midAmount > 0.01 {
            let blurMid = CIFilter.gaussianBlur()
            blurMid.inputImage = skin.clampedToExtent()
            blurMid.radius = max(1.5, resScale * (3.0 + midAmount * 7.5))
            if let blurredMid = blurMid.outputImage?.cropped(to: extent) {
                let mixMid = CIFilter.dissolveTransition()
                mixMid.inputImage = skin
                mixMid.targetImage = blurredMid
                mixMid.time = min(0.82, midAmount * 0.72)
                if let out = mixMid.outputImage { skin = out }
            }
        }

        // 2. Dải thô (loang màu) + Đều màu da
        let coarseAmount = max(0.0, min(1.0, Float((settings.skinEvenness * 0.65 + max(0, settings.skinCoarseBand) * 0.75) / 100.0)))
        if coarseAmount > 0.01 {
            let blurCoarse = CIFilter.gaussianBlur()
            blurCoarse.inputImage = skin.clampedToExtent()
            blurCoarse.radius = max(4.0, resScale * (10.0 + coarseAmount * 14.0))
            if let blurredCoarse = blurCoarse.outputImage?.cropped(to: extent) {
                let mixCoarse = CIFilter.dissolveTransition()
                mixCoarse.inputImage = skin
                mixCoarse.targetImage = blurredCoarse
                mixCoarse.time = min(0.55, coarseAmount * 0.45)
                if let out = mixCoarse.outputImage { skin = out }
            }
        }

        // 3. Chi tiết mịn (-100 làm mịn thêm, +100 tăng nét lỗ chân lông/chi tiết)
        if abs(settings.skinFineDetail) > 1.0 {
            if settings.skinFineDetail > 0 {
                let sharp = CIFilter.sharpenLuminance()
                sharp.inputImage = skin
                sharp.sharpness = Float(settings.skinFineDetail / 100.0) * 1.1
                if let out = sharp.outputImage { skin = out }
            } else {
                let soft = CIFilter.gaussianBlur()
                soft.inputImage = skin.clampedToExtent()
                soft.radius = max(1.0, resScale * Float(-settings.skinFineDetail / 100.0) * 3.5)
                if let blurred = soft.outputImage?.cropped(to: extent) {
                    let mix = CIFilter.dissolveTransition()
                    mix.inputImage = skin
                    mix.targetImage = blurred
                    mix.time = Float(-settings.skinFineDetail / 100.0) * 0.55
                    if let out = mix.outputImage { skin = out }
                }
            }
        }

        // B. Độ sáng da, Tương phản da, Độ đậm màu da
        let brightShift = Float(settings.skinBrighten / 100.0)
        if abs(brightShift) > 0.01 {
            let gamma = CIFilter.gammaAdjust()
            gamma.inputImage = skin
            gamma.power = max(0.55, min(1.55, 1.0 - brightShift * 0.38))
            if let out = gamma.outputImage { skin = out }
        }

        let skinContrastVal = 1.0 + Float(settings.skinContrast / 100.0) * 0.35
        let skinSatVal = 1.0 + Float(settings.skinSaturation / 100.0) * 0.45
        if abs(skinContrastVal - 1.0) > 0.01 || abs(skinSatVal - 1.0) > 0.01 {
            let cc = CIFilter.colorControls()
            cc.inputImage = skin
            cc.contrast = max(0.6, min(1.5, skinContrastVal))
            cc.saturation = max(0.4, min(1.6, skinSatVal))
            if let out = cc.outputImage { skin = out }
        }

        // C. Sắc da (Hồng đào <-> Vàng ấm)
        if abs(settings.skinToneShift) > 1.0 {
            let shift = Float(settings.skinToneShift / 100.0)
            let tone = CIFilter.temperatureAndTint()
            tone.inputImage = skin
            tone.neutral = CIVector(x: 6500, y: 0)
            // Negative = trắng hồng đào; Positive = ấm mật ong
            tone.targetNeutral = CIVector(
                x: 6500 + CGFloat(shift * 950.0),
                y: CGFloat(-shift * 26.0)
            )
            if let out = tone.outputImage { skin = out }
        }

        // D. Vùng tối da / Giảm quầng thâm & Vùng sáng da / Giảm bóng dầu
        let shadowLift = Float((settings.skinDarkCircles * 0.75 + settings.skinShadows * 0.65) / 100.0)
        let highlightControl = 1.0 - Float((settings.skinReduceShine * 0.65 - settings.skinHighlights * 0.45) / 100.0)
        if abs(shadowLift) > 0.01 || abs(highlightControl - 1.0) > 0.01 {
            let hs = CIFilter.highlightShadowAdjust()
            hs.inputImage = skin
            hs.shadowAmount = max(-0.8, min(0.95, shadowLift))
            hs.highlightAmount = max(0.35, min(1.0, highlightControl))
            if let out = hs.outputImage { skin = out }
        }

        // E. Glow da (căng bóng nhẹ trên vùng da)
        if settings.skinGlow > 1.0 {
            let bloom = CIFilter.bloom()
            bloom.inputImage = skin.clampedToExtent()
            bloom.radius = max(3.0, resScale * 8.0)
            bloom.intensity = Float(settings.skinGlow / 100.0) * 0.55
            if let bloomed = bloom.outputImage?.cropped(to: extent) {
                let mix = CIFilter.dissolveTransition()
                mix.inputImage = skin
                mix.targetImage = bloomed
                mix.time = Float(settings.skinGlow / 100.0) * 0.5
                if let out = mix.outputImage { skin = out }
            }
        }

        // F. Tạo mặt nạ kết hợp: AI Chủ thể (Vision) × Màu da (YCbCr Cube) + Độ mềm viền
        let skinColorCube = CIFilter.colorCubeWithColorSpace()
        skinColorCube.inputImage = base
        skinColorCube.cubeDimension = Float(skinCubeDim)
        skinColorCube.cubeData = skinCubeData
        skinColorCube.colorSpace = CGColorSpaceCreateDeviceRGB()

        var combinedMask = personMask
        if let skinColorMask = skinColorCube.outputImage {
            let mult = CIFilter.multiplyCompositing()
            mult.inputImage = personMask
            mult.backgroundImage = skinColorMask
            if let intersected = mult.outputImage?.cropped(to: extent) {
                combinedMask = intersected
            }
        }

        // Apply Độ mềm viền (feather) to the AI mask
        let featherRadius = max(1.0, resScale * Float(settings.skinMaskFeather / 100.0) * 6.0)
        let feather = CIFilter.gaussianBlur()
        feather.inputImage = combinedMask.clampedToExtent()
        feather.radius = featherRadius
        let finalMask = feather.outputImage?.cropped(to: extent) ?? combinedMask

        // Blend edited skin strictly inside the AI subject-skin mask (background stays 100% untouched!)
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

        let splitRatio = CGFloat(max(0.35, min(0.82, legLinePosition)))
        let splitY = (origH * splitRatio).rounded()
        let topH = splitY
        let origBottomH = origH - splitY
        let stretchedBottomH = (origBottomH * CGFloat(1.0 + legStretch * 0.26)).rounded()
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
