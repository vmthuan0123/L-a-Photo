import Foundation

struct CubeLUTData {
    let name: String
    let dimension: Int
    let data: Data
}

enum PresetParser {
    static func parseCubeLUT(from url: URL) throws -> CubeLUTData {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let content = try String(contentsOf: url, encoding: .utf8)
        let lines = content.components(separatedBy: .newlines)

        var dimension = 0
        var values: [Float] = []

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") { continue }

            if line.uppercased().hasPrefix("LUT_3D_SIZE") {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 2, let size = Int(parts[1]) {
                    dimension = size
                    values.reserveCapacity(size * size * size * 4)
                }
                continue
            }

            if line.uppercased().hasPrefix("TITLE") ||
               line.uppercased().hasPrefix("DOMAIN_") ||
               line.uppercased().hasPrefix("LUT_1D_SIZE") {
                continue
            }

            let parts = line.split(whereSeparator: { $0.isWhitespace })
            if parts.count == 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                values.append(r)
                values.append(g)
                values.append(b)
                values.append(1.0)
            }
        }

        guard dimension >= 2, values.count == dimension * dimension * dimension * 4 else {
            throw NSError(
                domain: "CubeLUTParser",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "File .cube không đúng định dạng 3D LUT."]
            )
        }

        let byteCount = values.count * MemoryLayout<Float>.size
        let data = values.withUnsafeBytes { Data($0.prefix(byteCount)) }
        return CubeLUTData(name: url.deletingPathExtension().lastPathComponent, dimension: dimension, data: data)
    }

    static func parseXMP(from url: URL) throws -> ColorSettings {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }

        let content = try String(contentsOf: url, encoding: .utf8)
        var settings = ColorSettings.default

        func extract(_ key: String) -> Double? {
            let pattern = "crs:\(key)=\"([^\"]+)\""
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: content, range: NSRange(content.startIndex..., in: content)),
                  let range = Range(match.range(at: 1), in: content) else {
                return nil
            }
            return Double(content[range])
        }

        if let exp = extract("Exposure2012") {
            settings.exposure = max(-2.0, min(2.0, exp))
        }
        if let contrast = extract("Contrast2012") {
            settings.contrast = max(0.5, min(1.5, 1.0 + contrast / 200.0))
        }
        if let sat = extract("Saturation") {
            settings.saturation = max(0.0, min(2.0, 1.0 + sat / 100.0))
        }
        if let vib = extract("Vibrance") {
            settings.vibrance = max(-1.0, min(1.0, vib / 100.0))
        }
        if let temp = extract("Temperature") {
            let normalized = temp > 500 ? (temp - 5500.0) / 50.0 : temp
            settings.temperature = max(-100.0, min(100.0, normalized))
        }
        if let tint = extract("Tint") {
            settings.tint = max(-100.0, min(100.0, tint))
        }
        if let highlights = extract("Highlights2012") {
            settings.highlights = max(0.0, min(1.0, 1.0 + highlights / 200.0))
        }
        if let shadows = extract("Shadows2012") {
            settings.shadows = max(-1.0, min(1.0, shadows / 100.0))
        }

        return settings
    }
}
