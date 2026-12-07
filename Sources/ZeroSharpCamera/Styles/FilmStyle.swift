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
    var vignette: Float = 0          // 暗角 0…1
    var exposure: Float = 0          // 曝光 -2…2 EV
    var contrast: Float = 0          // 对比度 -1…1
    var saturation: Float = 0        // 饱和度 -1…1
    var temperature: Float = 0       // 色温 -1（冷）…1（暖）
    var skinProtect: Float = 0.35    // 肤色保护 0…1
    var neutralProtect: Float = 0.35 // 中性灰保护 0…1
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
        map[style.id] ?? style.defaults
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
