import Foundation

struct ColorSettings: Equatable, Codable {
    // Chỉnh màu cơ bản (giữ tương thích 100% với .xmp & preset cũ)
    var exposure: Double = 0.0        // -2.0 ... 2.0
    var contrast: Double = 1.0        // 0.5 ... 1.5
    var saturation: Double = 1.0      // 0.0 ... 2.0
    var vibrance: Double = 0.0        // -1.0 ... 1.0
    var temperature: Double = 0.0     // -100 ... 100
    var tint: Double = 0.0            // -100 ... 100
    var highlights: Double = 1.0      // 0.0 ... 1.0 (tương thích XMP cũ)
    var shadows: Double = 0.0         // -1.0 ... 1.0
    var lutIntensity: Double = 1.0    // 0.0 ... 1.0

    // Chỉnh màu nâng cao (theo AutoColor: -100 ... 100)
    var isBlackAndWhite: Bool = false
    var whites: Double = 0.0          // -100 ... 100 (Điểm trắng)
    var blacks: Double = 0.0          // -100 ... 100 (Điểm đen)
    var texture: Double = 0.0         // -100 ... 100 (Texture)
    var clarity: Double = 0.0         // -100 ... 100 (Clarity)
    var dehaze: Double = 0.0          // -100 ... 100 (Khử mờ)

    // Đường cong (Tone Curve: -100 ... 100)
    var curveHighlights: Double = 0.0
    var curveMidtones: Double = 0.0
    var curveShadows: Double = 0.0

    // Theo vùng AI (Chủ thể vs Hậu cảnh: -100 ... 100)
    var aiSubjectExposure: Double = 0.0
    var aiSubjectContrast: Double = 0.0
    var aiSubjectTemp: Double = 0.0
    var aiSubjectSat: Double = 0.0
    var aiBgExposure: Double = 0.0
    var aiBgContrast: Double = 0.0
    var aiBgTemp: Double = 0.0
    var aiBgSat: Double = 0.0

    // Chi tiết & Hiệu ứng (0 ... 100 hoặc -100 ... 100)
    var detailSharpen: Double = 0.0      // 0 ... 100
    var detailNoiseReduce: Double = 0.0  // 0 ... 100
    var effectVignette: Double = 0.0     // -100 ... 100
    var effectGrain: Double = 0.0        // 0 ... 100

    // Cắt & Xoay
    var rotationQuarters: Int = 0        // 0, 1, 2, 3 (x90 độ)
    var flipHorizontal: Bool = false
    var cropAspectIndex: Int = 0         // 0: Gốc, 1: 1:1, 2: 4:5, 3: 3:2, 4: 16:9

    // AI Màu da (dải số theo AutoColor: 0...100 hoặc -100...100)
    var skinAutoEnabled: Bool = true
    var skinMasterLevel: Double = 70.0
    var skinSmooth: Double = 0.0
    var skinToneShift: Double = 0.0
    var skinEvenness: Double = 0.0
    var skinBrighten: Double = 0.0
    var skinSaturation: Double = 0.0
    var skinGlow: Double = 0.0
    var skinReduceShine: Double = 0.0
    var skinDarkCircles: Double = 0.0
    var skinContrast: Double = 0.0

    // Làm mịn 3 dải tần số (Frequency Separation)
    var skinFineDetail: Double = 0.0
    var skinMidBand: Double = 0.0
    var skinCoarseBand: Double = 0.0
    var skinShadows: Double = 0.0
    var skinHighlights: Double = 0.0
    var skinMaskFeather: Double = 50.0

    // Chỉnh dáng
    var legStretch: Double = 0.0
    var legLinePosition: Double = 0.58
    var bodySlim: Double = 0.0
    var waistSlim: Double = 0.0
    var waistPosition: Double = 0.48
    var faceSlim: Double = 0.0

    static let `default` = ColorSettings()

    var hasAnyRegionalAIAdjustment: Bool {
        abs(aiSubjectExposure) > 0.5 ||
        abs(aiSubjectContrast) > 0.5 ||
        abs(aiSubjectTemp) > 0.5 ||
        abs(aiSubjectSat) > 0.5 ||
        abs(aiBgExposure) > 0.5 ||
        abs(aiBgContrast) > 0.5 ||
        abs(aiBgTemp) > 0.5 ||
        abs(aiBgSat) > 0.5
    }

    var hasAnySkinAdjustment: Bool {
        skinAutoEnabled && skinMasterLevel > 0.5 && (
            skinSmooth > 0.5 ||
            abs(skinToneShift) > 0.5 ||
            skinEvenness > 0.5 ||
            abs(skinBrighten) > 0.5 ||
            abs(skinSaturation) > 0.5 ||
            skinGlow > 0.5 ||
            skinReduceShine > 0.5 ||
            skinDarkCircles > 0.5 ||
            abs(skinContrast) > 0.5 ||
            abs(skinFineDetail) > 0.5 ||
            abs(skinMidBand) > 0.5 ||
            abs(skinCoarseBand) > 0.5 ||
            abs(skinShadows) > 0.5 ||
            abs(skinHighlights) > 0.5
        )
    }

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
        isBlackAndWhite: Bool = false,
        whites: Double = 0.0,
        blacks: Double = 0.0,
        texture: Double = 0.0,
        clarity: Double = 0.0,
        dehaze: Double = 0.0,
        curveHighlights: Double = 0.0,
        curveMidtones: Double = 0.0,
        curveShadows: Double = 0.0,
        aiSubjectExposure: Double = 0.0,
        aiSubjectContrast: Double = 0.0,
        aiSubjectTemp: Double = 0.0,
        aiSubjectSat: Double = 0.0,
        aiBgExposure: Double = 0.0,
        aiBgContrast: Double = 0.0,
        aiBgTemp: Double = 0.0,
        aiBgSat: Double = 0.0,
        detailSharpen: Double = 0.0,
        detailNoiseReduce: Double = 0.0,
        effectVignette: Double = 0.0,
        effectGrain: Double = 0.0,
        rotationQuarters: Int = 0,
        flipHorizontal: Bool = false,
        cropAspectIndex: Int = 0,
        skinAutoEnabled: Bool = true,
        skinMasterLevel: Double = 70.0,
        skinSmooth: Double = 0.0,
        skinToneShift: Double = 0.0,
        skinEvenness: Double = 0.0,
        skinBrighten: Double = 0.0,
        skinSaturation: Double = 0.0,
        skinGlow: Double = 0.0,
        skinReduceShine: Double = 0.0,
        skinDarkCircles: Double = 0.0,
        skinContrast: Double = 0.0,
        skinFineDetail: Double = 0.0,
        skinMidBand: Double = 0.0,
        skinCoarseBand: Double = 0.0,
        skinShadows: Double = 0.0,
        skinHighlights: Double = 0.0,
        skinMaskFeather: Double = 50.0,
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
        self.isBlackAndWhite = isBlackAndWhite
        self.whites = whites
        self.blacks = blacks
        self.texture = texture
        self.clarity = clarity
        self.dehaze = dehaze
        self.curveHighlights = curveHighlights
        self.curveMidtones = curveMidtones
        self.curveShadows = curveShadows
        self.aiSubjectExposure = aiSubjectExposure
        self.aiSubjectContrast = aiSubjectContrast
        self.aiSubjectTemp = aiSubjectTemp
        self.aiSubjectSat = aiSubjectSat
        self.aiBgExposure = aiBgExposure
        self.aiBgContrast = aiBgContrast
        self.aiBgTemp = aiBgTemp
        self.aiBgSat = aiBgSat
        self.detailSharpen = detailSharpen
        self.detailNoiseReduce = detailNoiseReduce
        self.effectVignette = effectVignette
        self.effectGrain = effectGrain
        self.rotationQuarters = rotationQuarters
        self.flipHorizontal = flipHorizontal
        self.cropAspectIndex = cropAspectIndex
        self.skinAutoEnabled = skinAutoEnabled
        self.skinMasterLevel = skinMasterLevel
        self.skinSmooth = skinSmooth
        self.skinToneShift = skinToneShift
        self.skinEvenness = skinEvenness
        self.skinBrighten = skinBrighten
        self.skinSaturation = skinSaturation
        self.skinGlow = skinGlow
        self.skinReduceShine = skinReduceShine
        self.skinDarkCircles = skinDarkCircles
        self.skinContrast = skinContrast
        self.skinFineDetail = skinFineDetail
        self.skinMidBand = skinMidBand
        self.skinCoarseBand = skinCoarseBand
        self.skinShadows = skinShadows
        self.skinHighlights = skinHighlights
        self.skinMaskFeather = skinMaskFeather
        self.legStretch = legStretch
        self.legLinePosition = legLinePosition
        self.bodySlim = bodySlim
        self.waistSlim = waistSlim
        self.waistPosition = waistPosition
        self.faceSlim = faceSlim
    }

    enum CodingKeys: String, CodingKey {
        case exposure, contrast, saturation, vibrance, temperature, tint, highlights, shadows, lutIntensity
        case isBlackAndWhite, whites, blacks, texture, clarity, dehaze
        case curveHighlights, curveMidtones, curveShadows
        case aiSubjectExposure, aiSubjectContrast, aiSubjectTemp, aiSubjectSat
        case aiBgExposure, aiBgContrast, aiBgTemp, aiBgSat
        case detailSharpen, detailNoiseReduce, effectVignette, effectGrain
        case rotationQuarters, flipHorizontal, cropAspectIndex
        case skinAutoEnabled, skinMasterLevel, skinSmooth, skinToneShift, skinEvenness, skinBrighten
        case skinSaturation, skinGlow, skinReduceShine, skinDarkCircles, skinContrast
        case skinFineDetail, skinMidBand, skinCoarseBand, skinShadows, skinHighlights, skinMaskFeather
        case legStretch, legLinePosition, bodySlim, waistSlim, waistPosition, faceSlim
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

        isBlackAndWhite = try c.decodeIfPresent(Bool.self, forKey: .isBlackAndWhite) ?? false
        whites = try c.decodeIfPresent(Double.self, forKey: .whites) ?? 0.0
        blacks = try c.decodeIfPresent(Double.self, forKey: .blacks) ?? 0.0
        texture = try c.decodeIfPresent(Double.self, forKey: .texture) ?? 0.0
        clarity = try c.decodeIfPresent(Double.self, forKey: .clarity) ?? 0.0
        dehaze = try c.decodeIfPresent(Double.self, forKey: .dehaze) ?? 0.0

        curveHighlights = try c.decodeIfPresent(Double.self, forKey: .curveHighlights) ?? 0.0
        curveMidtones = try c.decodeIfPresent(Double.self, forKey: .curveMidtones) ?? 0.0
        curveShadows = try c.decodeIfPresent(Double.self, forKey: .curveShadows) ?? 0.0

        aiSubjectExposure = try c.decodeIfPresent(Double.self, forKey: .aiSubjectExposure) ?? 0.0
        aiSubjectContrast = try c.decodeIfPresent(Double.self, forKey: .aiSubjectContrast) ?? 0.0
        aiSubjectTemp = try c.decodeIfPresent(Double.self, forKey: .aiSubjectTemp) ?? 0.0
        aiSubjectSat = try c.decodeIfPresent(Double.self, forKey: .aiSubjectSat) ?? 0.0
        aiBgExposure = try c.decodeIfPresent(Double.self, forKey: .aiBgExposure) ?? 0.0
        aiBgContrast = try c.decodeIfPresent(Double.self, forKey: .aiBgContrast) ?? 0.0
        aiBgTemp = try c.decodeIfPresent(Double.self, forKey: .aiBgTemp) ?? 0.0
        aiBgSat = try c.decodeIfPresent(Double.self, forKey: .aiBgSat) ?? 0.0

        detailSharpen = try c.decodeIfPresent(Double.self, forKey: .detailSharpen) ?? 0.0
        detailNoiseReduce = try c.decodeIfPresent(Double.self, forKey: .detailNoiseReduce) ?? 0.0
        effectVignette = try c.decodeIfPresent(Double.self, forKey: .effectVignette) ?? 0.0
        effectGrain = try c.decodeIfPresent(Double.self, forKey: .effectGrain) ?? 0.0

        rotationQuarters = try c.decodeIfPresent(Int.self, forKey: .rotationQuarters) ?? 0
        flipHorizontal = try c.decodeIfPresent(Bool.self, forKey: .flipHorizontal) ?? false
        cropAspectIndex = try c.decodeIfPresent(Int.self, forKey: .cropAspectIndex) ?? 0

        skinAutoEnabled = try c.decodeIfPresent(Bool.self, forKey: .skinAutoEnabled) ?? true
        skinMasterLevel = try c.decodeIfPresent(Double.self, forKey: .skinMasterLevel) ?? 70.0
        skinSmooth = try c.decodeIfPresent(Double.self, forKey: .skinSmooth) ?? 0.0
        skinToneShift = try c.decodeIfPresent(Double.self, forKey: .skinToneShift) ?? 0.0
        skinEvenness = try c.decodeIfPresent(Double.self, forKey: .skinEvenness) ?? 0.0
        skinBrighten = try c.decodeIfPresent(Double.self, forKey: .skinBrighten) ?? 0.0
        skinSaturation = try c.decodeIfPresent(Double.self, forKey: .skinSaturation) ?? 0.0
        skinGlow = try c.decodeIfPresent(Double.self, forKey: .skinGlow) ?? 0.0
        skinReduceShine = try c.decodeIfPresent(Double.self, forKey: .skinReduceShine) ?? 0.0
        skinDarkCircles = try c.decodeIfPresent(Double.self, forKey: .skinDarkCircles) ?? 0.0
        skinContrast = try c.decodeIfPresent(Double.self, forKey: .skinContrast) ?? 0.0
        skinFineDetail = try c.decodeIfPresent(Double.self, forKey: .skinFineDetail) ?? 0.0
        skinMidBand = try c.decodeIfPresent(Double.self, forKey: .skinMidBand) ?? 0.0
        skinCoarseBand = try c.decodeIfPresent(Double.self, forKey: .skinCoarseBand) ?? 0.0
        skinShadows = try c.decodeIfPresent(Double.self, forKey: .skinShadows) ?? 0.0
        skinHighlights = try c.decodeIfPresent(Double.self, forKey: .skinHighlights) ?? 0.0
        skinMaskFeather = try c.decodeIfPresent(Double.self, forKey: .skinMaskFeather) ?? 50.0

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
            settings: ColorSettings(exposure: 0.25, contrast: 1.05, saturation: 1.08, vibrance: 0.2, temperature: -8, tint: 4, highlights: 0.92, shadows: 0.2, skinMasterLevel: 70, skinSmooth: 55, skinEvenness: 35, skinBrighten: 18, skinMidBand: 30)
        ),
        ColorPreset(
            name: "Chân dung ấm",
            settings: ColorSettings(exposure: 0.15, contrast: 1.08, saturation: 1.05, vibrance: 0.15, temperature: 18, tint: 6, highlights: 0.88, shadows: 0.15, skinMasterLevel: 70, skinSmooth: 60, skinToneShift: 15, skinEvenness: 40, skinMidBand: 35)
        ),
        ColorPreset(
            name: "Film nhẹ",
            settings: ColorSettings(exposure: 0.05, contrast: 1.12, saturation: 0.92, vibrance: 0.1, temperature: 12, tint: -5, highlights: 0.85, shadows: 0.25, skinMasterLevel: 50, skinSmooth: 35)
        ),
        ColorPreset(
            name: "Hàn Quốc",
            settings: ColorSettings(exposure: 0.35, contrast: 0.96, saturation: 0.94, vibrance: 0.15, temperature: -12, tint: 8, highlights: 0.95, shadows: 0.3, skinMasterLevel: 80, skinSmooth: 75, skinToneShift: -22, skinEvenness: 50, skinBrighten: 32, skinGlow: 20, skinMidBand: 45)
        )
    ]
}
