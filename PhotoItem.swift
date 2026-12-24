import Foundation
import ImageIO
import UIKit

struct PhotoMetadata: Equatable {
    let fileName: String
    let fileSizeBytes: Int
    let fileSizeText: String
    let formatLabel: String
    let pixelWidth: Int
    let pixelHeight: Int
    let resolutionText: String
    let aspectRatioText: String
    let cameraModel: String
    let lensModel: String
    let isoText: String
    let apertureText: String
    let shutterText: String
    let focalLengthText: String
    let exposureBiasText: String
    let meteringModeText: String
    let whiteBalanceText: String
    let flashText: String
    let colorSpaceText: String
    let captureDateText: String

    var quickSummary: String {
        var parts: [String] = []
        if apertureText != "—" { parts.append(apertureText) }
        if shutterText != "—" { parts.append(shutterText) }
        if isoText != "—" { parts.append(isoText) }
        if focalLengthText != "—" {
            let shortFocal = focalLengthText.components(separatedBy: " (").first ?? focalLengthText
            parts.append(shortFocal)
        }
        if parts.isEmpty {
            return "\(pixelWidth) × \(pixelHeight) · \(fileSizeText)"
        }
        return parts.joined(separator: "  ·  ")
    }

    static func extract(from data: Data?, image: UIImage, fileName: String) -> PhotoMetadata {
        let sizeBytes = data?.count ?? 0
        let sizeText: String
        if sizeBytes >= 1_048_576 {
            sizeText = String(format: "%.2f MB", Double(sizeBytes) / 1_048_576.0)
        } else if sizeBytes >= 1024 {
            sizeText = String(format: "%.0f KB", Double(sizeBytes) / 1024.0)
        } else {
            sizeText = "—"
        }

        let ext = (fileName as NSString).pathExtension.uppercased()
        let formatLabel: String
        switch ext {
        case "RAF": formatLabel = "RAF (Fujifilm RAW)"
        case "JPG", "JPEG": formatLabel = "JPEG"
        case "HEIC", "HEIF": formatLabel = "HEIC"
        case "PNG": formatLabel = "PNG"
        case "DNG": formatLabel = "DNG (RAW)"
        default: formatLabel = ext.isEmpty ? "JPEG" : ext
        }

        var pxW = Int((image.size.width * image.scale).rounded())
        var pxH = Int((image.size.height * image.scale).rounded())

        var cameraModel = "—"
        var lensModel = "—"
        var isoText = "—"
        var apertureText = "—"
        var shutterText = "—"
        var focalLengthText = "—"
        var exposureBiasText = "—"
        var meteringModeText = "—"
        var whiteBalanceText = "—"
        var flashText = "—"
        var colorSpaceText = "—"
        var captureDateText = "—"

        if let rawData = data,
           let src = CGImageSourceCreateWithData(rawData as CFData, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {

            if let w = props[kCGImagePropertyPixelWidth] as? Int, w > 0 { pxW = w }
            if let h = props[kCGImagePropertyPixelHeight] as? Int, h > 0 { pxH = h }

            if let profile = props[kCGImagePropertyProfileName] as? String, !profile.isEmpty {
                colorSpaceText = profile
            } else if let colorModel = props[kCGImagePropertyColorModel] as? String {
                colorSpaceText = colorModel
            }

            let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
            let exifAux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any]

            let make = (tiff?[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let model = (tiff?[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !model.isEmpty {
                if !make.isEmpty && !model.lowercased().hasPrefix(make.lowercased()) {
                    cameraModel = "\(make) \(model)"
                } else {
                    cameraModel = model
                }
            } else if !make.isEmpty {
                cameraModel = make
            }

            if let lens = exif?[kCGImagePropertyExifLensModel] as? String, !lens.isEmpty {
                lensModel = lens.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let auxLens = exifAux?[kCGImagePropertyExifAuxLensModel] as? String, !auxLens.isEmpty {
                lensModel = auxLens.trimmingCharacters(in: .whitespacesAndNewlines)
            }

            if let isoArr = exif?[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber], let firstISO = isoArr.first {
                isoText = "ISO \(firstISO.intValue)"
            }

            if let fNum = exif?[kCGImagePropertyExifFNumber] as? Double, fNum > 0 {
                if fNum == floor(fNum) {
                    apertureText = String(format: "f/%.0f", fNum)
                } else {
                    apertureText = String(format: "f/%.1f", fNum)
                }
            }

            if let expTime = exif?[kCGImagePropertyExifExposureTime] as? Double, expTime > 0 {
                if expTime >= 1.0 {
                    shutterText = String(format: "%.1f s", expTime)
                } else {
                    let denom = Int((1.0 / expTime).rounded())
                    shutterText = "1/\(max(1, denom)) s"
                }
            }

            if let fl = exif?[kCGImagePropertyExifFocalLength] as? Double, fl > 0 {
                let flStr = fl == floor(fl) ? String(format: "%.0f mm", fl) : String(format: "%.1f mm", fl)
                if let fl35 = exif?[kCGImagePropertyExifFocalLenIn35mmFilm] as? Int, fl35 > 0 {
                    focalLengthText = "\(flStr) (\(fl35)mm eq)"
                } else {
                    focalLengthText = flStr
                }
            }

            if let bias = exif?[kCGImagePropertyExifExposureBiasValue] as? Double {
                if abs(bias) < 0.05 {
                    exposureBiasText = "0.0 EV"
                } else {
                    exposureBiasText = String(format: "%+.1f EV", bias)
                }
            }

            if let metering = exif?[kCGImagePropertyExifMeteringMode] as? Int {
                switch metering {
                case 1: meteringModeText = "Trung bình (Average)"
                case 2: meteringModeText = "Ưu tiên trung tâm"
                case 3: meteringModeText = "Đo điểm (Spot)"
                case 4: meteringModeText = "Đa điểm (Multi-Spot)"
                case 5: meteringModeText = "Đa vùng (Multi-Segment)"
                case 6: meteringModeText = "Một phần (Partial)"
                default: meteringModeText = "Khác (\(metering))"
                }
            }

            if let wb = exif?[kCGImagePropertyExifWhiteBalance] as? Int {
                whiteBalanceText = (wb == 0) ? "Tự động (Auto)" : "Thủ công (Manual)"
            }

            if let flash = exif?[kCGImagePropertyExifFlash] as? Int {
                let fired = (flash & 0x1) != 0
                flashText = fired ? "Có đánh đèn Flash" : "Không đánh Flash"
            }

            if let dt = exif?[kCGImagePropertyExifDateTimeOriginal] as? String, !dt.isEmpty {
                captureDateText = formatExifDate(dt)
            } else if let dt = tiff?[kCGImagePropertyTIFFDateTime] as? String, !dt.isEmpty {
                captureDateText = formatExifDate(dt)
            }
        }

        let mp = Double(pxW * pxH) / 1_000_000.0
        let resText = String(format: "%d × %d px (%.1f MP)", pxW, pxH, mp)
        let aspectText = formatAspectRatio(width: pxW, height: pxH)

        return PhotoMetadata(
            fileName: fileName,
            fileSizeBytes: sizeBytes,
            fileSizeText: sizeText,
            formatLabel: formatLabel,
            pixelWidth: pxW,
            pixelHeight: pxH,
            resolutionText: resText,
            aspectRatioText: aspectText,
            cameraModel: cameraModel,
            lensModel: lensModel,
            isoText: isoText,
            apertureText: apertureText,
            shutterText: shutterText,
            focalLengthText: focalLengthText,
            exposureBiasText: exposureBiasText,
            meteringModeText: meteringModeText,
            whiteBalanceText: whiteBalanceText,
            flashText: flashText,
            colorSpaceText: colorSpaceText,
            captureDateText: captureDateText
        )
    }

    private static func formatExifDate(_ raw: String) -> String {
        // EXIF format: "YYYY:MM:DD HH:MM:SS" -> "DD/MM/YYYY HH:MM:SS"
        let parts = raw.components(separatedBy: " ")
        guard parts.count >= 2 else { return raw }
        let dParts = parts[0].components(separatedBy: ":")
        if dParts.count == 3 {
            return "\(dParts[2])/\(dParts[1])/\(dParts[0]) \(parts[1])"
        }
        return raw
    }

    private static func formatAspectRatio(width: Int, height: Int) -> String {
        guard width > 0, height > 0 else { return "—" }
        let ratio = Double(max(width, height)) / Double(min(width, height))
        let isPortrait = height > width
        let base: String
        if abs(ratio - 1.5) < 0.04 { base = isPortrait ? "2:3" : "3:2" }
        else if abs(ratio - (4.0 / 3.0)) < 0.04 { base = isPortrait ? "3:4" : "4:3" }
        else if abs(ratio - (16.0 / 9.0)) < 0.05 { base = isPortrait ? "9:16" : "16:9" }
        else if abs(ratio - 1.25) < 0.04 { base = isPortrait ? "4:5" : "5:4" }
        else if abs(ratio - 1.0) < 0.03 { base = "1:1" }
        else { base = String(format: "%.2f:1", ratio) }
        return base
    }
}

struct CapturedPhoto: Identifiable, Equatable {
    let id: UUID
    let image: UIImage
    let thumbnail: UIImage
    let rawData: Data?
    let metadata: PhotoMetadata
    let addedAt: Date

    static func == (lhs: CapturedPhoto, rhs: CapturedPhoto) -> Bool {
        lhs.id == rhs.id
    }

    static func make(image: UIImage, rawData: Data?, fileName: String) -> CapturedPhoto {
        let thumb = makeThumbnail(from: image, maxSide: 440)
        let meta = PhotoMetadata.extract(from: rawData, image: image, fileName: fileName)
        return CapturedPhoto(
            id: UUID(),
            image: image,
            thumbnail: thumb,
            rawData: rawData,
            metadata: meta,
            addedAt: Date()
        )
    }

    private static func makeThumbnail(from image: UIImage, maxSide: CGFloat) -> UIImage {
        let w = image.size.width
        let h = image.size.height
        let longest = max(w, h)
        guard longest > maxSide, longest > 0 else { return image }
        let scale = maxSide / longest
        let targetSize = CGSize(width: (w * scale).rounded(), height: (h * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetSize))
        }
    }
}
