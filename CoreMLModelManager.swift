import CoreGraphics
import CoreImage
import CoreML
import CoreVideo
import Foundation
import UIKit

final class CoreMLModelManager {
    static let shared = CoreMLModelManager()

    private let lock = NSLock()
    private var faceParsingModel: MLModel?
    private var rmbgModel: MLModel?
    private var didAttemptLoadFaceParsing = false
    private var didAttemptLoadRMBG = false

    private init() {}

    var isFaceParsingAvailable: Bool {
        loadFaceParsingIfNeeded() != nil
    }

    var isRMBGAvailable: Bool {
        loadRMBGIfNeeded() != nil
    }

    var activeEngineLabel: String {
        let fp = isFaceParsingAvailable
        let rm = isRMBGAvailable
        if fp && rm { return "CoreML (FaceParsing + RMBG)" }
        if fp { return "CoreML (FaceParsing)" }
        if rm { return "CoreML (RMBG)" }
        return "Apple Vision AI"
    }

    // MARK: - Model Loading (supports both Bundle root and Bundle/Resources)

    private func findCompiledModelURL(named name: String) -> URL? {
        if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc") {
            return url
        }
        if let url = Bundle.main.url(forResource: name, withExtension: "mlmodelc", subdirectory: "Resources") {
            return url
        }
        return nil
    }

    private func loadFaceParsingIfNeeded() -> MLModel? {
        lock.lock()
        defer { lock.unlock() }
        if didAttemptLoadFaceParsing { return faceParsingModel }
        didAttemptLoadFaceParsing = true
        guard let url = findCompiledModelURL(named: "FaceParsing") else { return nil }
        let config = MLModelConfiguration()
        config.computeUnits = .all
        faceParsingModel = try? MLModel(contentsOf: url, configuration: config)
        return faceParsingModel
    }

    private func loadRMBGIfNeeded() -> MLModel? {
        lock.lock()
        defer { lock.unlock() }
        if didAttemptLoadRMBG { return rmbgModel }
        didAttemptLoadRMBG = true
        guard let url = findCompiledModelURL(named: "RMBG_1_4") else { return nil }
        let config = MLModelConfiguration()
        // RMBG-1.4 is verified against cpuOnly for FP32 numerical stability
        config.computeUnits = .cpuOnly
        rmbgModel = try? MLModel(contentsOf: url, configuration: config)
        return rmbgModel
    }

    // MARK: - 1. RMBG-1.4 High-Res Portrait / Subject Alpha Matting (1024×1024)

    /// Returns a full-resolution CIImage grayscale alpha matte (white = subject, black = background)
    /// aligned 1:1 to `fullExtent` (origin 0,0), or nil if RMBG-1.4 is unavailable.
    func predictSubjectMatte(from uprightCG: CGImage, fullExtent: CGRect) -> CIImage? {
        guard let model = loadRMBGIfNeeded(),
              let (inputName, inputDesc) = model.modelDescription.inputDescriptionsByName.first else {
            return nil
        }

        let inputProvider: MLDictionaryFeatureProvider?
        if inputDesc.type == .image, let constraint = inputDesc.imageConstraint {
            guard let pb = makePixelBuffer(from: uprightCG, width: constraint.pixelsWide, height: constraint.pixelsHigh) else {
                return nil
            }
            inputProvider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)])
        } else if inputDesc.type == .multiArray, let constraint = inputDesc.multiArrayConstraint {
            let (h, w) = spatialSize(from: constraint.shape, defaultSize: 1024)
            guard let arr = makeNormalizedMultiArray(
                from: uprightCG,
                width: w,
                height: h,
                shape: constraint.shape,
                mean: (0.5, 0.5, 0.5),
                std: (1.0, 1.0, 1.0)
            ) else { return nil }
            inputProvider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)])
        } else {
            return nil
        }

        guard let provider = inputProvider,
              let output = try? model.prediction(from: provider) else {
            return nil
        }

        // Inspect output dynamically (CVPixelBuffer or MLMultiArray)
        for outName in model.modelDescription.outputDescriptionsByName.keys {
            guard let fv = output.featureValue(for: outName) else { continue }
            if fv.type == .image, let outPB = fv.imageBufferValue {
                let rawCI = CIImage(cvPixelBuffer: outPB)
                let sx = fullExtent.width / max(1.0, rawCI.extent.width)
                let sy = fullExtent.height / max(1.0, rawCI.extent.height)
                return rawCI
                    .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                    .cropped(to: fullExtent)
            }
            if fv.type == .multiArray, let outArr = fv.multiArrayValue {
                if let matteCG = decodeMatteMultiArray(outArr) {
                    let rawCI = CIImage(cgImage: matteCG)
                    let sx = fullExtent.width / max(1.0, rawCI.extent.width)
                    let sy = fullExtent.height / max(1.0, rawCI.extent.height)
                    return rawCI
                        .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
                        .cropped(to: fullExtent)
                }
            }
        }
        return nil
    }

    // MARK: - 2. BiSeNet FaceParsing (19 Semantic Facial Regions: Skin, Nose, Neck, Eyes, Lips, Hair...)

    /// Runs FaceParsing on a padded crop around each detected face, returning a full-resolution CIImage
    /// where facial skin + nose + ears + neck = 1.0 and eyes/brows/lips/hair/glasses/clothes/bg = 0.0.
    func predictFaceSkinMask(
        from uprightCG: CGImage,
        faces: [DetectedFaceInfo],
        fullExtent: CGRect
    ) -> CIImage? {
        guard !faces.isEmpty,
              let model = loadFaceParsingIfNeeded(),
              let (inputName, inputDesc) = model.modelDescription.inputDescriptionsByName.first else {
            return nil
        }

        let cgW = CGFloat(uprightCG.width)
        let cgH = CGFloat(uprightCG.height)
        guard cgW > 8, cgH > 8, fullExtent.width > 8, fullExtent.height > 8 else { return nil }

        let scaleXToCG = cgW / fullExtent.width
        let scaleYToCG = cgH / fullExtent.height

        var compositeMask: CIImage? = nil

        for face in faces.prefix(4) {
            // Expand face rect into a square crop covering forehead, hair, ears, jaw & neck
            let side = max(face.rect.width * 1.9, face.rect.height * 2.0)
            let cx = face.rect.midX
            let cy = face.rect.midY - face.rect.height * 0.05 // Slightly lower to include neck
            let ciCrop = CGRect(
                x: max(0, cx - side * 0.5),
                y: max(0, cy - side * 0.5),
                width: min(fullExtent.width, side),
                height: min(fullExtent.height, side)
            ).intersection(fullExtent)
            guard ciCrop.width >= 24, ciCrop.height >= 24 else { continue }

            // Convert CIImage bottom-left crop to CGImage top-left crop
            let cgCrop = CGRect(
                x: (ciCrop.minX * scaleXToCG).rounded(.down),
                y: ((fullExtent.height - ciCrop.maxY) * scaleYToCG).rounded(.down),
                width: (ciCrop.width * scaleXToCG).rounded(.up),
                height: (ciCrop.height * scaleYToCG).rounded(.up)
            ).intersection(CGRect(x: 0, y: 0, width: cgW, height: cgH))

            guard cgCrop.width >= 16, cgCrop.height >= 16,
                  let faceCG = uprightCG.cropping(to: cgCrop) else { continue }

            guard let cropSkinCG = runFaceParsingSingleCrop(
                model: model,
                inputName: inputName,
                inputDesc: inputDesc,
                cropCG: faceCG
            ) else { continue }

            let maskCI = CIImage(cgImage: cropSkinCG)
                .transformed(by: CGAffineTransform(
                    scaleX: ciCrop.width / max(1.0, CGFloat(cropSkinCG.width)),
                    y: ciCrop.height / max(1.0, CGFloat(cropSkinCG.height))
                ))
                .transformed(by: CGAffineTransform(translationX: ciCrop.minX, y: ciCrop.minY))

            let blackBg = CIImage(color: .black).cropped(to: fullExtent)
            let placed = maskCI.composited(over: blackBg).cropped(to: fullExtent)

            if let existing = compositeMask {
                let maxBlend = CIFilter.lightenBlendMode()
                maxBlend.inputImage = placed
                maxBlend.backgroundImage = existing
                compositeMask = maxBlend.outputImage?.cropped(to: fullExtent) ?? existing
            } else {
                compositeMask = placed
            }
        }

        return compositeMask
    }

    private func runFaceParsingSingleCrop(
        model: MLModel,
        inputName: String,
        inputDesc: MLFeatureDescription,
        cropCG: CGImage
    ) -> CGImage? {
        let provider: MLDictionaryFeatureProvider?
        if inputDesc.type == .image, let constraint = inputDesc.imageConstraint {
            guard let pb = makePixelBuffer(from: cropCG, width: constraint.pixelsWide, height: constraint.pixelsHigh) else {
                return nil
            }
            provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(pixelBuffer: pb)])
        } else if inputDesc.type == .multiArray, let constraint = inputDesc.multiArrayConstraint {
            let (h, w) = spatialSize(from: constraint.shape, defaultSize: 512)
            // BiSeNet CelebAMask-HQ uses standard ImageNet mean/std normalization
            guard let arr = makeNormalizedMultiArray(
                from: cropCG,
                width: w,
                height: h,
                shape: constraint.shape,
                mean: (0.485, 0.456, 0.406),
                std: (0.229, 0.224, 0.225)
            ) else { return nil }
            provider = try? MLDictionaryFeatureProvider(dictionary: [inputName: MLFeatureValue(multiArray: arr)])
        } else {
            return nil
        }

        guard let validProvider = provider,
              let output = try? model.prediction(from: validProvider) else {
            return nil
        }

        // Find primary segmentation multiArray output
        for outName in model.modelDescription.outputDescriptionsByName.keys {
            if let arr = output.featureValue(for: outName)?.multiArrayValue {
                if let skinCG = decodeFaceParsingSkinMask(arr) {
                    return skinCG
                }
            }
        }
        return nil
    }

    // MARK: - Tensor Decoding Helpers

    /// CelebAMask-HQ 19 classes:
    /// 0:bg, 1:skin, 2:l_brow, 3:r_brow, 4:l_eye, 5:r_eye, 6:eye_g, 7:l_ear, 8:r_ear,
    /// 9:ear_r, 10:nose, 11:mouth, 12:u_lip, 13:l_lip, 14:neck, 15:neck_l, 16:cloth, 17:hair, 18:hat
    private func isPureSkinClass(_ cls: Int) -> Bool {
        return cls == 1 || cls == 7 || cls == 8 || cls == 10 || cls == 14
    }

    private func decodeFaceParsingSkinMask(_ arr: MLMultiArray) -> CGImage? {
        let dims = arr.shape.map { $0.intValue }
        let strides = arr.strides.map { $0.intValue }

        // Case A: Logits [1, 19, H, W] or [19, H, W]
        if (dims.count == 4 && dims[1] == 19) || (dims.count == 3 && dims[0] == 19) {
            let is4D = (dims.count == 4)
            let h = is4D ? dims[2] : dims[1]
            let w = is4D ? dims[3] : dims[2]
            let cStride = is4D ? strides[1] : strides[0]
            let yStride = is4D ? strides[2] : strides[1]
            let xStride = is4D ? strides[3] : strides[2]
            guard h > 8, w > 8 else { return nil }

            var bytes = [UInt8](repeating: 0, count: w * h)
            if arr.dataType == .float32 {
                let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
                for y in 0..<h {
                    let rowBase = y * yStride
                    for x in 0..<w {
                        let pxBase = rowBase + x * xStride
                        var bestClass = 0
                        var bestVal = ptr[pxBase]
                        for c in 1..<19 {
                            let v = ptr[pxBase + c * cStride]
                            if v > bestVal {
                                bestVal = v
                                bestClass = c
                            }
                        }
                        if isPureSkinClass(bestClass) {
                            bytes[y * w + x] = 255
                        }
                    }
                }
            } else {
                for y in 0..<h {
                    let rowBase = y * yStride
                    for x in 0..<w {
                        let pxBase = rowBase + x * xStride
                        var bestClass = 0
                        var bestVal = arr[pxBase].floatValue
                        for c in 1..<19 {
                            let v = arr[pxBase + c * cStride].floatValue
                            if v > bestVal {
                                bestVal = v
                                bestClass = c
                            }
                        }
                        if isPureSkinClass(bestClass) {
                            bytes[y * w + x] = 255
                        }
                    }
                }
            }
            return makeGrayscaleCGImage(bytes: bytes, width: w, height: h)
        }

        // Case B: Argmax class-ID map [1, H, W] or [H, W] or [1, 1, H, W]
        let h: Int
        let w: Int
        let yStride: Int
        let xStride: Int
        if dims.count == 2 {
            h = dims[0]; w = dims[1]; yStride = strides[0]; xStride = strides[1]
        } else if dims.count == 3 {
            h = dims[1]; w = dims[2]; yStride = strides[1]; xStride = strides[2]
        } else if dims.count == 4 {
            h = dims[2]; w = dims[3]; yStride = strides[2]; xStride = strides[3]
        } else {
            return nil
        }
        guard h > 8, w > 8 else { return nil }

        var bytes = [UInt8](repeating: 0, count: w * h)
        if arr.dataType == .int32 {
            let ptr = arr.dataPointer.bindMemory(to: Int32.self, capacity: arr.count)
            for y in 0..<h {
                let rowBase = y * yStride
                for x in 0..<w {
                    let cls = Int(ptr[rowBase + x * xStride])
                    if isPureSkinClass(cls) {
                        bytes[y * w + x] = 255
                    }
                }
            }
        } else {
            for y in 0..<h {
                let rowBase = y * yStride
                for x in 0..<w {
                    let cls = Int(arr[rowBase + x * xStride].intValue)
                    if isPureSkinClass(cls) {
                        bytes[y * w + x] = 255
                    }
                }
            }
        }
        return makeGrayscaleCGImage(bytes: bytes, width: w, height: h)
    }

    private func decodeMatteMultiArray(_ arr: MLMultiArray) -> CGImage? {
        let dims = arr.shape.map { $0.intValue }
        let strides = arr.strides.map { $0.intValue }
        let h: Int
        let w: Int
        let yStride: Int
        let xStride: Int

        if dims.count == 4 {
            h = dims[2]; w = dims[3]; yStride = strides[2]; xStride = strides[3]
        } else if dims.count == 3 {
            h = dims[1]; w = dims[2]; yStride = strides[1]; xStride = strides[2]
        } else if dims.count == 2 {
            h = dims[0]; w = dims[1]; yStride = strides[0]; xStride = strides[1]
        } else {
            return nil
        }
        guard h > 8, w > 8 else { return nil }

        var minVal: Float = .greatestFiniteMagnitude
        var maxVal: Float = -.greatestFiniteMagnitude
        var raw = [Float](repeating: 0, count: w * h)

        if arr.dataType == .float32 {
            let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
            for y in 0..<h {
                let rowBase = y * yStride
                for x in 0..<w {
                    let v = ptr[rowBase + x * xStride]
                    raw[y * w + x] = v
                    if v < minVal { minVal = v }
                    if v > maxVal { maxVal = v }
                }
            }
        } else {
            for y in 0..<h {
                let rowBase = y * yStride
                for x in 0..<w {
                    let v = arr[rowBase + x * xStride].floatValue
                    raw[y * w + x] = v
                    if v < minVal { minVal = v }
                    if v > maxVal { maxVal = v }
                }
            }
        }

        let span = maxVal - minVal
        guard span > 1e-4 else { return nil }

        // If output is already roughly in [0, 1], clamp cleanly; otherwise min-max normalize
        let alreadyNormalized = (minVal >= -0.05 && maxVal <= 1.05)
        var bytes = [UInt8](repeating: 0, count: w * h)
        for i in 0..<(w * h) {
            let v: Float
            if alreadyNormalized {
                v = max(0.0, min(1.0, raw[i]))
            } else {
                v = max(0.0, min(1.0, (raw[i] - minVal) / span))
            }
            bytes[i] = UInt8((v * 255.0).rounded())
        }
        return makeGrayscaleCGImage(bytes: bytes, width: w, height: h)
    }

    // MARK: - Low-Level Image / Buffer Helpers

    private func spatialSize(from shape: [NSNumber], defaultSize: Int) -> (Int, Int) {
        let dims = shape.map { $0.intValue }
        if dims.count >= 2 {
            let h = dims[dims.count - 2]
            let w = dims[dims.count - 1]
            if h >= 64 && w >= 64 { return (h, w) }
        }
        return (defaultSize, defaultSize)
    }

    private func makePixelBuffer(from cgImage: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        )
        guard status == kCVReturnSuccess, let buffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(
            data: baseAddr,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }

    private func makeNormalizedMultiArray(
        from cgImage: CGImage,
        width: Int,
        height: Int,
        shape: [NSNumber],
        mean: (Float, Float, Float),
        std: (Float, Float, Float)
    ) -> MLMultiArray? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: &rgba,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))

        guard let arr = try? MLMultiArray(shape: shape, dataType: .float32) else { return nil }
        let ptr = arr.dataPointer.bindMemory(to: Float.self, capacity: arr.count)
        let planeSize = width * height
        for y in 0..<height {
            for x in 0..<width {
                let idx = (y * width + x) * 4
                let r = (Float(rgba[idx]) / 255.0 - mean.0) / std.0
                let g = (Float(rgba[idx + 1]) / 255.0 - mean.1) / std.1
                let b = (Float(rgba[idx + 2]) / 255.0 - mean.2) / std.2
                let outIdx = y * width + x
                ptr[outIdx] = r
                ptr[planeSize + outIdx] = g
                ptr[2 * planeSize + outIdx] = b
            }
        }
        return arr
    }

    private func makeGrayscaleCGImage(bytes: [UInt8], width: Int, height: Int) -> CGImage? {
        let data = Data(bytes)
        guard let provider = CGDataProvider(data: data as CFData) else { return nil }
        return CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 8,
            bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }
}
