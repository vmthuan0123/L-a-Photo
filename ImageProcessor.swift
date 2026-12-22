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


    // MARK: - AI Tự động chuẩn hóa (Histogram + Gray-World WB + Vision Chủ thể)
    func computeAIAutoColor(for image: UIImage, baseSettings: ColorSettings) -> ColorSettings {
        guard let baseCI = CIImage(image: image) else { return baseSettings }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: image.imageOrientation))
        let extent = oriented.extent
        let subject = analyzeSubject(for: image)

        // Downscale for ultra-fast histogram & average analysis
        let maxSide = max(extent.width, extent.height)
        let scale = maxSide > 512 ? (512.0 / maxSide) : 1.0
        let small = oriented.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let smallExtent = small.extent

        // 1. Measure overall RGB average
        var avgRGBA: [UInt8] = [128, 128, 128, 255]
        if let avgFilter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: small,
            kCIInputExtentKey: CIVector(cgRect: smallExtent)
        ]), let avgImg = avgFilter.outputImage {
            context.render(avgImg, toBitmap: &avgRGBA, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        }

        let avgR = Double(avgRGBA[0]) / 255.0
        let avgG = Double(avgRGBA[1]) / 255.0
        let avgB = Double(avgRGBA[2]) / 255.0
        var targetLuma = 0.299 * avgR + 0.587 * avgG + 0.114 * avgB

        // 2. If AI detected a person subject, also measure subject brightness to rescue backlit portraits!
        var subjectPopExp: Double = 0.0
        if let personMask = subject.personMask {
            let smallMask = personMask.transformed(by: CGAffineTransform(scaleX: scale, y: scale)).cropped(to: smallExtent)
            let mult = CIFilter.multiplyCompositing()
            mult.inputImage = small
            mult.backgroundImage = smallMask
            if let maskedSub = mult.outputImage,
               let subAvgF = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: maskedSub, kCIInputExtentKey: CIVector(cgRect: smallExtent)]),
               let maskAvgF = CIFilter(name: "CIAreaAverage", parameters: [kCIInputImageKey: smallMask, kCIInputExtentKey: CIVector(cgRect: smallExtent)]),
               let subAvgImg = subAvgF.outputImage,
               let maskAvgImg = maskAvgF.outputImage {
                var subPix: [UInt8] = [0, 0, 0, 255]
                var maskPix: [UInt8] = [0, 0, 0, 255]
                context.render(subAvgImg, toBitmap: &subPix, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                context.render(maskAvgImg, toBitmap: &maskPix, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
                let coverage = max(0.05, Double(maskPix[0]) / 255.0)
                let subR = min(1.0, (Double(subPix[0]) / 255.0) / coverage)
                let subG = min(1.0, (Double(subPix[1]) / 255.0) / coverage)
                let subB = min(1.0, (Double(subPix[2]) / 255.0) / coverage)
                let subLuma = 0.299 * subR + 0.587 * subG + 0.114 * subB
                // If subject is noticeably darker than background (backlit), gently lift subject exposure via AI Regional mask!
                if subLuma < targetLuma - 0.06 {
                    subjectPopExp = min(35.0, (targetLuma - subLuma) * 110.0)
                }
                // Blend subject luminance weight into overall metering
                targetLuma = targetLuma * 0.45 + subLuma * 0.55
            }
        }

        // 3. Measure 64-bin luminance histogram for dynamic range (blacks/whites/contrast/dehaze)
        var histData = [Float](repeating: 0, count: 64 * 4)
        if let histFilter = CIFilter(name: "CIAreaHistogram", parameters: [
            kCIInputImageKey: small,
            kCIInputExtentKey: CIVector(cgRect: smallExtent),
            "inputCount": 64,
            "inputScale": 1.0
        ]), let histImg = histFilter.outputImage {
            context.render(histImg, toBitmap: &histData, rowBytes: 64 * 4 * MemoryLayout<Float>.size, bounds: CGRect(x: 0, y: 0, width: 64, height: 1), format: .RGBAf, colorSpace: CGColorSpaceCreateDeviceRGB())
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

        // Balanced exposure targeting ~0.48 mid-gray (gentle, natural limits)
        let desiredLuma = 0.48
        let evDelta = max(-0.85, min(0.95, (desiredLuma - targetLuma) * 2.1))
        next.exposure = evDelta

        // Soft Gray-World White Balance correction (45% strength to preserve natural mood)
        let rbDiff = avgB - avgR
        next.temperature = max(-35.0, min(35.0, rbDiff * 130.0))
        let gExcess = avgG - (avgR + avgB) * 0.5
        next.tint = max(-25.0, min(25.0, gExcess * 120.0))

        // Dynamic range & contrast
        if dynamicSpan < 0.65 {
            next.contrast = min(1.22, 1.0 + (0.70 - dynamicSpan) * 0.45)
            next.dehaze = min(28.0, (0.70 - dynamicSpan) * 55.0)
            next.clarity = 12.0
        } else {
            next.contrast = 1.04
            next.dehaze = 5.0
            next.clarity = 8.0
        }

        // Highlights & Shadows recovery
        next.highlights = p95 > 0.90 ? 0.84 : 0.94
        next.shadows = p05 < 0.12 ? 0.28 : 0.12
        next.whites = p95 < 0.84 ? min(35.0, (0.88 - p95) * 140.0) : 0.0
        next.blacks = p05 > 0.14 ? max(-35.0, -(p05 - 0.10) * 140.0) : 0.0

        // Natural vibrancy boost
        next.vibrance = 0.18
        next.saturation = 1.04
        next.texture = 8.0

        // Apply AI subject fill-light if backlit
        next.aiSubjectExposure = subjectPopExp

        return next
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

        // MARK: - 3. AI Theo vùng (Chủ thể vs Hậu cảnh) & AI Chỉnh da 3 dải tần số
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

        // MARK: - 4b. Chi tiết (Nét, Khử nhiễu) & Hiệu ứng (Vignette, Hạt phim)
        if settings.detailNoiseReduce > 0.5 {
            let nr = CIFilter.noiseReduction()
            nr.inputImage = current
            nr.noiseLevel = Float(settings.detailNoiseReduce / 100.0) * 0.08
            nr.sharpness = 0.4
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

        if settings.bodySlim > 0.01 || settings.legStretch > 0.01 {
            finalImage = applyGeometricBodyReshape(
                image: finalImage,
                bodySlim: settings.bodySlim,
                legStretch: settings.legStretch,
                legLinePosition: settings.legLinePosition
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
        softMaskFilter.radius = max(2.0, resScale * 4.5)
        let subjectMask = softMaskFilter.outputImage?.cropped(to: extent) ?? personMask

        // 1. Chủ thể (AI Subject)
        if abs(settings.aiSubjectExposure) > 0.5 || abs(settings.aiSubjectContrast) > 0.5 ||
           abs(settings.aiSubjectTemp) > 0.5 || abs(settings.aiSubjectSat) > 0.5 {
            var sub = result
            if abs(settings.aiSubjectExposure) > 0.5 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = sub
                f.ev = Float(settings.aiSubjectExposure / 100.0) * 1.5
                if let out = f.outputImage { sub = out }
            }
            if abs(settings.aiSubjectContrast) > 0.5 || abs(settings.aiSubjectSat) > 0.5 {
                let f = CIFilter.colorControls()
                f.inputImage = sub
                f.contrast = max(0.5, min(1.5, 1.0 + Float(settings.aiSubjectContrast / 100.0) * 0.4))
                f.saturation = max(0.0, min(2.0, 1.0 + Float(settings.aiSubjectSat / 100.0) * 0.7))
                if let out = f.outputImage { sub = out }
            }
            if abs(settings.aiSubjectTemp) > 0.5 {
                let f = CIFilter.temperatureAndTint()
                f.inputImage = sub
                f.neutral = CIVector(x: 6500, y: 0)
                f.targetNeutral = CIVector(x: 6500 + CGFloat(settings.aiSubjectTemp * 28.0), y: 0)
                if let out = f.outputImage { sub = out }
            }
            let blend = CIFilter.blendWithMask()
            blend.inputImage = sub
            blend.backgroundImage = result
            blend.maskImage = subjectMask
            if let out = blend.outputImage?.cropped(to: extent) { result = out }
        }

        // 2. Hậu cảnh / Nền (AI Background = inverted subject mask)
        if abs(settings.aiBgExposure) > 0.5 || abs(settings.aiBgContrast) > 0.5 ||
           abs(settings.aiBgTemp) > 0.5 || abs(settings.aiBgSat) > 0.5 {
            var bg = result
            if abs(settings.aiBgExposure) > 0.5 {
                let f = CIFilter.exposureAdjust()
                f.inputImage = bg
                f.ev = Float(settings.aiBgExposure / 100.0) * 1.5
                if let out = f.outputImage { bg = out }
            }
            if abs(settings.aiBgContrast) > 0.5 || abs(settings.aiBgSat) > 0.5 {
                let f = CIFilter.colorControls()
                f.inputImage = bg
                f.contrast = max(0.5, min(1.5, 1.0 + Float(settings.aiBgContrast / 100.0) * 0.4))
                f.saturation = max(0.0, min(2.0, 1.0 + Float(settings.aiBgSat / 100.0) * 0.7))
                if let out = f.outputImage { bg = out }
            }
            if abs(settings.aiBgTemp) > 0.5 {
                let f = CIFilter.temperatureAndTint()
                f.inputImage = bg
                f.neutral = CIVector(x: 6500, y: 0)
                f.targetNeutral = CIVector(x: 6500 + CGFloat(settings.aiBgTemp * 28.0), y: 0)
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
