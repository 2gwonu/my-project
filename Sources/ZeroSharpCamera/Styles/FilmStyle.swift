import Foundation

enum StyleCategory: String, Codable, CaseIterable, Identifiable {
    case original
    case digital
    case negative
    case slide
    case blackWhite
    case imported

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original: return "原片"
        case .digital: return "数码直出"
        case .negative: return "彩色负片"
        case .slide: return "彩色反转片"
        case .blackWhite: return "黑白"
        case .imported: return "导入"
        }
    }

    var shortTitle: String {
        switch self {
        case .original: return "原片"
        case .digital: return "数码"
        case .negative: return "负片"
        case .slide: return "反转"
        case .blackWhite: return "黑白"
        case .imported: return "导入"
        }
    }

    var sortOrder: Int {
        switch self {
        case .original: return 0
        case .digital: return 1
        case .negative: return 2
        case .slide: return 3
        case .blackWhite: return 4
        case .imported: return 5
        }
    }
}

/// 每个风格可调的全部参数（会按风格分别记住）
struct StyleAdjustments: Codable, Equatable, Hashable {
    var strength: Float = 1          // 风格强度 0…1
    var grain: Float = 0             // 颗粒 0…1
    var grainSize: Float = 1         // 颗粒大小 0.5…2
    var halation: Float = 0          // 光晕 0…1
    /// 柔光 0…1。旧版本存下来的参数里没有这一项，读出来是 -1，表示“用这个风格的默认值”（见 StyleAdjustmentStore）
    var bloom: Float = 0
    var vignette: Float = 0          // 暗角 0…1
    var exposure: Float = 0          // 曝光 -2…2 EV
    var contrast: Float = 0          // 对比度 -1…1
    var saturation: Float = 0        // 饱和度 -1…1
    var temperature: Float = 0       // 色温 -1（冷）…1（暖）
    var skinProtect: Float = 0.35    // 肤色保护 0…1
    var neutralProtect: Float = 0.35 // 中性灰保护 0…1

    var filmTexture: Float = 0.65

    private enum CodingKeys: String, CodingKey {
        case strength, grain, grainSize, halation, bloom, vignette, exposure, contrast, saturation, temperature,
             skinProtect, neutralProtect, filmTexture
    }
}

extension StyleAdjustments {
    /// 手写解码：新加的参数在旧数据里没有时不报错（否则用户保存的全部风格调整都会读不出来）
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = StyleAdjustments()
        filmTexture = try c.decodeIfPresent(Float.self, forKey: .filmTexture) ?? d.filmTexture
        strength = try c.decodeIfPresent(Float.self, forKey: .strength) ?? d.strength
        grain = try c.decodeIfPresent(Float.self, forKey: .grain) ?? d.grain
        grainSize = try c.decodeIfPresent(Float.self, forKey: .grainSize) ?? d.grainSize
        halation = try c.decodeIfPresent(Float.self, forKey: .halation) ?? d.halation
        bloom = try c.decodeIfPresent(Float.self, forKey: .bloom) ?? -1
        vignette = try c.decodeIfPresent(Float.self, forKey: .vignette) ?? d.vignette
        exposure = try c.decodeIfPresent(Float.self, forKey: .exposure) ?? d.exposure
        contrast = try c.decodeIfPresent(Float.self, forKey: .contrast) ?? d.contrast
        saturation = try c.decodeIfPresent(Float.self, forKey: .saturation) ?? d.saturation
        temperature = try c.decodeIfPresent(Float.self, forKey: .temperature) ?? d.temperature
        skinProtect = try c.decodeIfPresent(Float.self, forKey: .skinProtect) ?? d.skinProtect
        neutralProtect = try c.decodeIfPresent(Float.self, forKey: .neutralProtect) ?? d.neutralProtect
    }
}

enum StyleSource: Hashable {
    case none
    case bundled(URL)
    case imported(URL)
}

struct FilmStyle: Identifiable, Hashable {
    static let originalID = "original"

    let id: String
    var name: String
    let category: StyleCategory
    let source: StyleSource
    let defaults: StyleAdjustments
    var isMonochrome: Bool = false
    var note: String? = nil
    /// 通俗中文名（来自 FilmStyleDefaults），例如“温暖人像”。导入的 LUT 没有，直接显示文件名。
    var nickname: String? = nil
    /// 原生算法的参数（见 NativeFilm）。非空且设置里打开了“原生算法”时，这个风格走原生算法。
    var native: NativeFilm? = nil

    /// 界面上的主标题：有中文名用中文名，否则用文件名
    var title: String { category == .imported ? name : (nickname ?? name) }
    /// 界面上的副标题：胶片型号；原片显示“不加滤镜”
    var subtitle: String {
        if category == .original { return "不加滤镜" }
        if category == .imported { return "导入" }
        return nickname == nil ? category.shortTitle : name
    }

    var usesLUT: Bool { category != .original }
    var allowsProtection: Bool { usesLUT && !isMonochrome && category != .blackWhite }

    static let original = FilmStyle(id: originalID, name: "原片", category: .original,
                                    source: .none, defaults: FilmStyleDefaults.original)
}

/// 胶片风格“原生算法”的参数。
///
/// 普通风格：RAW → 本 App 的数码色调曲线（已经把 RAW 压成一张 sRGB 照片）→ 再套 LUT。
/// LUT 原本就是为“一张已经渲染好的照片”设计的，所以高光里传感器还有的层次，在套 LUT 之前就被数码曲线压掉了。
///
/// 原生算法（专业胶片模拟软件的做法）：RAW 的场景线性数据先按“档数”做对数编码，
/// 一张专门烘焙的 3D LUT 一次性完成“胶片影调曲线 + 胶片颜色”：
/// - 影调：中灰及以下与普通版完全一致（数码曲线 + 原 LUT 的灰阶），
///   中灰 +0.5 档以上换成胶片的肩部：在 latitude 档范围内平滑滚降到白（负片宽容度大、反转片小），C1 连续，没有折点；
/// - 颜色：原 LUT 的颜色（去掉它自带的明暗变化，只保留色彩），所以色调和普通版是同一套；
/// - 高光：传感器某个通道快到顶时，颜色已经不可信，平滑地往中性、往白走，不会出现假色（天空发青、肤色发黄）。
/// 这不是“套到 RAW 上的 LUT 换个名字”：影调曲线是重新设计的，原 LUT 只提供颜色。
struct NativeFilm: Hashable {
    /// 中灰 +0.5 档以上，还要多少档才滚降到白
    let latitude: Float
    /// 高光走向白色的去饱和程度（0…1）
    let pathToWhite: Float

    /// 拍摄时为高光多留的余量（EV）：宽容度大的负片 / 黑白负片少曝光 0.7 档，冲洗时自动亮度补回，
    /// 成片亮度不变，传感器在高光里多记录 0.7 档，胶片的肩部才有东西可压。
    /// 反转片本来宽容度就小（2–2.5 档就到白），多留余量看不出区别，只会多一点暗部噪点，所以不留。
    var captureHeadroom: Float { latitude >= 3 ? 0.7 : 0 }

    /// 对数编码范围：相对中灰 0.18 的档数
    static let logLo: Float = -10
    static let logHi: Float = 6.5

    /// 每款胶片的宽容度（高光还能保留几档）和高光去饱和程度。
    /// 依据是各类胶片公认的特性：彩色负片过曝宽容度大（3–5 档），反转片小（约 1.5–2.5 档），
    /// 黑白负片介于两者之间。具体数值是按这些特性估的，不是实测胶片得来的。
    /// 数码直出（老 iPhone）本来就是模仿数码相机的直出，不用胶片肩部；导入的 LUT 不知道是什么，保持原样。
    static func preset(forFileName name: String, category: StyleCategory) -> NativeFilm? {
        let n = " " + FilmStyleDefaults.normalize(name) + " "
        func has(_ k: String) -> Bool { n.contains(" " + k + " ") }
        switch category {
        case .negative:
            if has("portra 160") || has("portra 400") { return NativeFilm(latitude: 4.5, pathToWhite: 0.55) }
            if has("portra 800") { return NativeFilm(latitude: 4.0, pathToWhite: 0.50) }
            if has("400h") { return NativeFilm(latitude: 4.5, pathToWhite: 0.60) }   // 高光发淡、偏粉彩
            if has("ektar") { return NativeFilm(latitude: 3.5, pathToWhite: 0.40) }  // 反差和饱和度都高的负片
            if has("reala") { return NativeFilm(latitude: 4.0, pathToWhite: 0.50) }
            return NativeFilm(latitude: 3.5, pathToWhite: 0.45)                      // Superia、Vista、Gold 等日常负片
        case .slide:
            if has("velvia") { return NativeFilm(latitude: 2.0, pathToWhite: 0.15) }
            if has("ektachrome") || has("kodachrome") { return NativeFilm(latitude: 2.0, pathToWhite: 0.20) }
            if has("astia") { return NativeFilm(latitude: 2.5, pathToWhite: 0.30) }  // 柔和的反转片
            return NativeFilm(latitude: 2.5, pathToWhite: 0.25)                      // Provia 等
        case .blackWhite:
            if has("acros") { return NativeFilm(latitude: 3.0, pathToWhite: 0.5) }
            if has("hp5") { return NativeFilm(latitude: 4.0, pathToWhite: 0.5) }
            return NativeFilm(latitude: 3.5, pathToWhite: 0.5)                       // Tri-X 等
        case .original, .digital, .imported:
            return nil
        }
    }
}

struct StyleGroup: Identifiable {
    let category: StyleCategory
    let styles: [FilmStyle]
    var id: String { category.rawValue }
}

/// 记住每个风格的调节结果
final class StyleAdjustmentStore {
    private let key = "styleAdjustments.v1"
    private var map: [String: StyleAdjustments] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: StyleAdjustments].self, from: data) {
            map = decoded
        }
    }

    func adjustments(for style: FilmStyle) -> StyleAdjustments {
        guard var a = map[style.id] else { return style.defaults }
        if a.bloom < 0 { a.bloom = style.defaults.bloom }   // 旧版本保存的参数没有柔光
        return a
    }

    func set(_ a: StyleAdjustments, for id: String) {
        map[id] = a
        save()
    }

    func reset(id: String) {
        map[id] = nil
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}
