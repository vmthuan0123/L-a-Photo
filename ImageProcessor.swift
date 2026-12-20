import CoreImage
import CoreImage.CIFilterBuiltins
import UIKit

final class ImageProcessor {
    static let shared = ImageProcessor()
    private let context: CIContext

    private init() {
        self.context = CIContext(options: [
            .workingColorSpace: CGColorSpace(name: CGColorSpace.extendedSRGB) as Any
        ])
    }

    func render(image: UIImage, settings: ColorSettings, lut: CubeLUTData?) -> UIImage {
        guard let baseCI = CIImage(image: image) else { return image }
        let oriented = baseCI.oriented(forExifOrientation: exifOrientation(from: image.imageOrientation))
        var current = oriented
        let extent = oriented.extent

        // MARK: - 1. Chỉnh màu & ánh sáng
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

        // MARK: - 2. Chỉnh da (Mịn da, Xóa khuyết điểm, Sáng da, Hồng/Ấm da, Độ nét)
        let totalSmooth = min(1.0, settings.skinSmooth + settings.blemishReduce * 0.65)
        if totalSmooth > 0.01 {
            let noise = CIFilter.noiseReduction()
            noise.inputImage = current
            noise.noiseLevel = Float(totalSmooth * 0.09)
            noise.sharpness = Float(max(0.05, 0.35 - totalSmooth * 0.25))
            if let smoothed = noise.outputImage {
                // Extra gentle gaussian soften when blemishReduce > 0
                var target = smoothed
                if settings.blemishReduce > 0.05 {
                    let blur = CIFilter.gaussianBlur()
                    blur.inputImage = smoothed.clampedToExtent()
                    blur.radius = Float(settings.blemishReduce * 2.2)
                    if let blurred = blur.outputImage?.cropped(to: extent) {
                        let mix = CIFilter.dissolveTransition()
                        mix.inputImage = smoothed
                        mix.targetImage = blurred
                        mix.time = Float(settings.blemishReduce * 0.35)
                        if let out = mix.outputImage { target = out }
                    }
                }
                let blend = CIFilter.dissolveTransition()
                blend.inputImage = current
                blend.targetImage = target
                blend.time = Float(min(0.85, totalSmooth * 0.78))
                if let out = blend.outputImage { current = out }
            }
        }

        if settings.skinBrighten > 0.01 {
            let gamma = CIFilter.gammaAdjust()
            gamma.inputImage = current
            // Lower gamma power brightens midtones (skin) without blowing out highlights
            gamma.power = Float(1.0 - settings.skinBrighten * 0.28)
            if let out = gamma.outputImage { current = out }
        }

        if abs(settings.skinWarmth) > 0.01 {
            let tone = CIFilter.temperatureAndTint()
            tone.inputImage = current
            tone.neutral = CIVector(x: 6500, y: 0)
            // Negative = hồng nhẹ / trắng hồng; Positive = ấm da mật ong
            tone.targetNeutral = CIVector(
                x: 6500 + CGFloat(settings.skinWarmth * 600.0),
                y: CGFloat(-settings.skinWarmth * 18.0 + (settings.skinWarmth < 0 ? 14.0 : 0.0))
            )
            if let out = tone.outputImage { current = out }
        }

        if settings.sharpen > 0.01 {
            let sharp = CIFilter.sharpenLuminance()
            sharp.inputImage = current
            sharp.sharpness = Float(settings.sharpen * 0.9)
            if let out = sharp.outputImage { current = out }
        }

        // MARK: - 3. 3D LUT (.cube)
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

        // MARK: - 4. Chỉnh dáng (Thon eo, Nhỏ mặt bằng CoreImage Distortion)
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
            return image
        }
        var finalImage = UIImage(cgImage: cgImage)

        // MARK: - 5. Chỉnh dáng hình học (Thon toàn thân & Kéo dài chân mượt)
        if settings.bodySlim > 0.01 || settings.legStretch > 0.01 {
            finalImage = applyGeometricBodyReshape(
                image: finalImage,
                bodySlim: settings.bodySlim,
                legStretch: settings.legStretch,
                legLinePosition: settings.legLinePosition
            )
        }

        return finalImage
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

        // Horizontal slim factor (1.0 -> 0.88)
        let widthFactor = CGFloat(1.0 - bodySlim * 0.12)
        let newW = max(1, (origW * widthFactor).rounded())

        // Vertical leg stretch below legLinePosition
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
