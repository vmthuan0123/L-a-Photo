import Foundation

struct ColorSettings: Equatable, Codable {
    // Chỉnh màu cơ bản
    var exposure: Double = 0.0        // -2.0 ... 2.0
    var contrast: Double = 1.0        // 0.5 ... 1.5
    var saturation: Double = 1.0      // 0.0 ... 2.0
    var vibrance: Double = 0.0        // -1.0 ... 1.0
    var temperature: Double = 0.0     // -100 ... 100
    var tint: Double = 0.0            // -100 ... 100
    var highlights: Double = 1.0      // 0.0 ... 1.0
    var shadows: Double = 0.0         // -1.0 ... 1.0
    var lutIntensity: Double = 1.0    // 0.0 ... 1.0

    // Chỉnh da
    var skinSmooth: Double = 0.0      // 0.0 ... 1.0
    var skinBrighten: Double = 0.0    // 0.0 ... 1.0
    var skinWarmth: Double = 0.0      // -1.0 ... 1.0 (hồng/ấm)
    var blemishReduce: Double = 0.0   // 0.0 ... 1.0
    var sharpen: Double = 0.0         // 0.0 ... 1.0

    // Chỉnh dáng
    var legStretch: Double = 0.0      // 0.0 ... 1.0
    var legLinePosition: Double = 0.58 // 0.40 ... 0.78 (vị trí đường kéo chân từ trên xuống)
    var bodySlim: Double = 0.0        // 0.0 ... 1.0
    var waistSlim: Double = 0.0       // 0.0 ... 1.0
    var waistPosition: Double = 0.48  // 0.30 ... 0.70 (vị trí eo từ trên xuống)
    var faceSlim: Double = 0.0        // 0.0 ... 1.0

    static let `default` = ColorSettings()

    init(
        exposure: Double = 0.0,
        contrast: Double = 1.0,
        saturation: Double = 1.0,
        vibrance: Double = 0.0,
        temperature: Double = 0.0,
        tint: Double = 0.0,
        highlights: Double = 1.0,
        shadows: Double = 0.0,
        lutIntensity: Double = 1.0,
        skinSmooth: Double = 0.0,
        skinBrighten: Double = 0.0,
        skinWarmth: Double = 0.0,
        blemishReduce: Double = 0.0,
        sharpen: Double = 0.0,
        legStretch: Double = 0.0,
        legLinePosition: Double = 0.58,
        bodySlim: Double = 0.0,
        waistSlim: Double = 0.0,
        waistPosition: Double = 0.48,
        faceSlim: Double = 0.0
    ) {
        self.exposure = exposure
        self.contrast = contrast
        self.saturation = saturation
        self.vibrance = vibrance
        self.temperature = temperature
        self.tint = tint
        self.highlights = highlights
        self.shadows = shadows
        self.lutIntensity = lutIntensity
        self.skinSmooth = skinSmooth
        self.skinBrighten = skinBrighten
        self.skinWarmth = skinWarmth
        self.blemishReduce = blemishReduce
        self.sharpen = sharpen
        self.legStretch = legStretch
        self.legLinePosition = legLinePosition
        self.bodySlim = bodySlim
        self.waistSlim = waistSlim
        self.waistPosition = waistPosition
        self.faceSlim = faceSlim
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exposure = try c.decodeIfPresent(Double.self, forKey: .exposure) ?? 0.0
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 1.0
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1.0
        vibrance = try c.decodeIfPresent(Double.self, forKey: .vibrance) ?? 0.0
        temperature = try c.decodeIfPresent(Double.self, forKey: .temperature) ?? 0.0
        tint = try c.decodeIfPresent(Double.self, forKey: .tint) ?? 0.0
        highlights = try c.decodeIfPresent(Double.self, forKey: .highlights) ?? 1.0
        shadows = try c.decodeIfPresent(Double.self, forKey: .shadows) ?? 0.0
        lutIntensity = try c.decodeIfPresent(Double.self, forKey: .lutIntensity) ?? 1.0
        skinSmooth = try c.decodeIfPresent(Double.self, forKey: .skinSmooth) ?? 0.0
        skinBrighten = try c.decodeIfPresent(Double.self, forKey: .skinBrighten) ?? 0.0
        skinWarmth = try c.decodeIfPresent(Double.self, forKey: .skinWarmth) ?? 0.0
        blemishReduce = try c.decodeIfPresent(Double.self, forKey: .blemishReduce) ?? 0.0
        sharpen = try c.decodeIfPresent(Double.self, forKey: .sharpen) ?? 0.0
        legStretch = try c.decodeIfPresent(Double.self, forKey: .legStretch) ?? 0.0
        legLinePosition = try c.decodeIfPresent(Double.self, forKey: .legLinePosition) ?? 0.58
        bodySlim = try c.decodeIfPresent(Double.self, forKey: .bodySlim) ?? 0.0
        waistSlim = try c.decodeIfPresent(Double.self, forKey: .waistSlim) ?? 0.0
        waistPosition = try c.decodeIfPresent(Double.self, forKey: .waistPosition) ?? 0.48
        faceSlim = try c.decodeIfPresent(Double.self, forKey: .faceSlim) ?? 0.0
    }
}

struct ColorPreset: Identifiable {
    let id = UUID()
    let name: String
    let settings: ColorSettings

    static let builtIn: [ColorPreset] = [
        ColorPreset(name: "Ảnh gốc", settings: .default),
        ColorPreset(
            name: "Trong trẻo",
            settings: ColorSettings(exposure: 0.25, contrast: 1.05, saturation: 1.08, vibrance: 0.2, temperature: -8, tint: 4, highlights: 0.92, shadows: 0.2, skinSmooth: 0.25, skinBrighten: 0.12)
        ),
        ColorPreset(
            name: "Chân dung ấm",
            settings: ColorSettings(exposure: 0.15, contrast: 1.08, saturation: 1.05, vibrance: 0.15, temperature: 18, tint: 6, highlights: 0.88, shadows: 0.15, skinSmooth: 0.3, skinWarmth: 0.15)
        ),
        ColorPreset(
            name: "Film nhẹ",
            settings: ColorSettings(exposure: 0.05, contrast: 1.12, saturation: 0.92, vibrance: 0.1, temperature: 12, tint: -5, highlights: 0.85, shadows: 0.25, skinSmooth: 0.15)
        ),
        ColorPreset(
            name: "Hàn Quốc",
            settings: ColorSettings(exposure: 0.35, contrast: 0.96, saturation: 0.94, vibrance: 0.15, temperature: -12, tint: 8, highlights: 0.95, shadows: 0.3, skinSmooth: 0.35, skinBrighten: 0.2, skinWarmth: -0.1)
        )
    ]
}
