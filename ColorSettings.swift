import Foundation

struct ColorSettings: Equatable, Codable {
    var exposure: Double = 0.0        // -2.0 ... 2.0
    var contrast: Double = 1.0        // 0.5 ... 1.5
    var saturation: Double = 1.0      // 0.0 ... 2.0
    var vibrance: Double = 0.0        // -1.0 ... 1.0
    var temperature: Double = 0.0     // -100 ... 100
    var tint: Double = 0.0            // -100 ... 100
    var highlights: Double = 1.0      // 0.0 ... 1.0
    var shadows: Double = 0.0         // -1.0 ... 1.0
    var skinSmooth: Double = 0.0      // 0.0 ... 1.0
    var lutIntensity: Double = 1.0    // 0.0 ... 1.0

    static let `default` = ColorSettings()
}

struct ColorPreset: Identifiable {
    let id = UUID()
    let name: String
    let settings: ColorSettings

    static let builtIn: [ColorPreset] = [
        ColorPreset(name: "Ảnh gốc", settings: .default),
        ColorPreset(
            name: "Trong trẻo",
            settings: ColorSettings(exposure: 0.25, contrast: 1.05, saturation: 1.08, vibrance: 0.2, temperature: -8, tint: 4, highlights: 0.92, shadows: 0.2, skinSmooth: 0.2)
        ),
        ColorPreset(
            name: "Chân dung ấm",
            settings: ColorSettings(exposure: 0.15, contrast: 1.08, saturation: 1.05, vibrance: 0.15, temperature: 18, tint: 6, highlights: 0.88, shadows: 0.15, skinSmooth: 0.25)
        ),
        ColorPreset(
            name: "Film nhẹ",
            settings: ColorSettings(exposure: 0.05, contrast: 1.12, saturation: 0.92, vibrance: 0.1, temperature: 12, tint: -5, highlights: 0.85, shadows: 0.25, skinSmooth: 0.1)
        ),
        ColorPreset(
            name: "Hàn Quốc",
            settings: ColorSettings(exposure: 0.35, contrast: 0.96, saturation: 0.94, vibrance: 0.15, temperature: -12, tint: 8, highlights: 0.95, shadows: 0.3, skinSmooth: 0.3)
        )
    ]
}
