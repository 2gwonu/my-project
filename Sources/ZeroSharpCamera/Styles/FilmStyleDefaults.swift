import Foundation

// ============================================================================
//  ⚙️ 风格默认值配置文件（想微调默认效果，只改这个文件就行）
// ============================================================================
//
//  App 启动时会读取 LUTs/ 文件夹里所有 .cube 文件，用“文件名”匹配下面的 presets：
//  文件名会先转成小写、把 _ 和 - 换成空格，然后按顺序查找关键词（按整词匹配），
//  第一个匹配上的条目决定该风格的分类和默认参数。
//  例如 “Kodak Portra 400 VC 4.cube” → 归一化为 “kodak portra 400 vc 4” → 匹配 "portra 400"。
//
//  没有匹配上的文件：按 slideKeywords / blackWhiteKeywords 判断分类，用对应的 fallback 默认值；
//  另外 App 会分析 LUT 数据本身，输出完全没有色彩的自动归为“黑白”。
//
//  nickname 是 App 里显示的通俗中文名（如“温暖人像”），胶片型号（文件名）显示在它下面的小字里。
//
//  各参数含义（都是 0…1，除特别说明）：
//    strength       风格强度（LUT 与原片的混合比例）
//    grain          颗粒强度
//    grainSize      颗粒大小（0.5…2，1 = 标准）
//    halation       光晕强度（感红层被片基反射光再曝光：亮处周围的红橙色晕）
//    bloom          柔光强度（光在乳剂和镜头里的漫射：亮处周围柔和发光、整体稍柔）
//    vignette       暗角强度
//    skinProtect    肤色保护（LUT 把肤色带偏时往回拉）
//    neutralProtect 中性灰保护（LUT 让白色/灰色物体偏色时往回拉）
//  曝光 / 对比度 / 饱和度 / 色温默认都是 0，由用户在 App 里调。
// ============================================================================

enum FilmStyleDefaults {

    struct Preset {
        let match: [String]          // 任意一个关键词匹配即可
        let nickname: String         // App 里显示的通俗中文名（胶片型号显示在下面一行小字）
        let category: StyleCategory
        let values: StyleAdjustments
    }

    static func make(strength: Float, grain: Float, grainSize: Float, halation: Float, bloom: Float = 0, vignette: Float,
                     skin: Float = 0.35, neutral: Float = 0.35) -> StyleAdjustments {
        StyleAdjustments(strength: strength, grain: grain, grainSize: grainSize, halation: halation, bloom: bloom,
                         vignette: vignette, exposure: 0, contrast: 0, saturation: 0, temperature: 0,
                         skinProtect: skin, neutralProtect: neutral)
    }

    /// “原片”：不套 LUT，最接近 Process Zero。默认不加任何效果层。
    static let original = make(strength: 1, grain: 0, grainSize: 1, halation: 0, vignette: 0, skin: 0, neutral: 0)

    // 负片：光晕略强、柔光中等；反转片：光晕弱、柔光弱（画面清透）、颗粒细；黑白：颗粒明显、光晕很弱（黑白胶片有防光晕层）、柔光中等
    static let presets: [Preset] = [
        // ---------- 数码直出（不是胶片：没有颗粒、没有光晕）----------
        // “Early iPhone.cube”按 iPhone 7 / 6s / 6s Plus / SE 机内直出拍 ColorChecker 的实测数据拟合（见 README）：
        // 单帧、无 HDR 的观感——中间调反差高、黑位沉、高光早到白、饱和度约 +16%、轻微偏暖。
        Preset(match: ["early iphone"], nickname: "老 iPhone 质感", category: .digital,
               values: make(strength: 1.0, grain: 0, grainSize: 1.0, halation: 0, vignette: 0.06, skin: 0, neutral: 0)),

        // ---------- 彩色负片 ----------
        Preset(match: ["portra 160"], nickname: "柔和人像", category: .negative,
               values: make(strength: 0.85, grain: 0.22, grainSize: 0.90, halation: 0.30, bloom: 0.30, vignette: 0.10)),
        Preset(match: ["portra 400"], nickname: "温暖人像", category: .negative,
               values: make(strength: 0.85, grain: 0.32, grainSize: 1.00, halation: 0.35, bloom: 0.35, vignette: 0.12)),
        Preset(match: ["portra 800"], nickname: "暖调颗粒", category: .negative,
               values: make(strength: 0.85, grain: 0.45, grainSize: 1.15, halation: 0.40, bloom: 0.40, vignette: 0.14)),
        Preset(match: ["ektar"], nickname: "鲜艳风景", category: .negative,
               values: make(strength: 0.85, grain: 0.12, grainSize: 0.80, halation: 0.28, bloom: 0.25, vignette: 0.10)),
        Preset(match: ["gold 200", "kodak gold", "gold"], nickname: "金色怀旧", category: .negative,
               values: make(strength: 0.85, grain: 0.30, grainSize: 1.00, halation: 0.35, bloom: 0.35, vignette: 0.14)),
        Preset(match: ["400h", "pro 400h"], nickname: "清新日系", category: .negative,
               values: make(strength: 0.85, grain: 0.30, grainSize: 1.00, halation: 0.32, bloom: 0.35, vignette: 0.10)),
        Preset(match: ["superia"], nickname: "富士日常", category: .negative,
               values: make(strength: 0.85, grain: 0.40, grainSize: 1.05, halation: 0.35, bloom: 0.35, vignette: 0.12)),
        Preset(match: ["reala"], nickname: "真实自然", category: .negative,
               values: make(strength: 0.85, grain: 0.15, grainSize: 0.85, halation: 0.28, bloom: 0.25, vignette: 0.10)),
        Preset(match: ["vista"], nickname: "暖黄怀旧", category: .negative,
               values: make(strength: 0.85, grain: 0.30, grainSize: 1.00, halation: 0.35, bloom: 0.35, vignette: 0.14)),
        Preset(match: ["160c", "160s", "160ns", "pro 160"], nickname: "淡雅人像", category: .negative,
               values: make(strength: 0.85, grain: 0.22, grainSize: 0.90, halation: 0.30, bloom: 0.30, vignette: 0.10)),

        // ---------- 彩色反转片 ----------
        Preset(match: ["velvia"], nickname: "浓郁风光", category: .slide,
               values: make(strength: 0.80, grain: 0.12, grainSize: 0.80, halation: 0.12, bloom: 0.15, vignette: 0.15)),
        Preset(match: ["provia"], nickname: "通透标准", category: .slide,
               values: make(strength: 0.85, grain: 0.15, grainSize: 0.85, halation: 0.12, bloom: 0.18, vignette: 0.12)),
        Preset(match: ["kodachrome"], nickname: "复古经典", category: .slide,
               values: make(strength: 0.85, grain: 0.20, grainSize: 0.90, halation: 0.15, bloom: 0.20, vignette: 0.15)),
        Preset(match: ["astia"], nickname: "柔美肤色", category: .slide,
               values: make(strength: 0.85, grain: 0.15, grainSize: 0.85, halation: 0.12, bloom: 0.20, vignette: 0.12)),
        Preset(match: ["ektachrome"], nickname: "高饱和", category: .slide,
               values: make(strength: 0.85, grain: 0.15, grainSize: 0.85, halation: 0.12, bloom: 0.15, vignette: 0.12)),
        Preset(match: ["sensia", "elite chrome"], nickname: "日常反转", category: .slide,
               values: make(strength: 0.85, grain: 0.15, grainSize: 0.85, halation: 0.12, bloom: 0.18, vignette: 0.12)),

        // ---------- 黑白 ----------
        Preset(match: ["tri x", "trix"], nickname: "硬朗黑白", category: .blackWhite,
               values: make(strength: 1.0, grain: 0.60, grainSize: 1.25, halation: 0.12, bloom: 0.30, vignette: 0.15, skin: 0, neutral: 0)),
        Preset(match: ["acros"], nickname: "细腻黑白", category: .blackWhite,
               values: make(strength: 1.0, grain: 0.35, grainSize: 0.95, halation: 0.10, bloom: 0.25, vignette: 0.12, skin: 0, neutral: 0)),
        Preset(match: ["hp5"], nickname: "经典黑白", category: .blackWhite,
               values: make(strength: 1.0, grain: 0.55, grainSize: 1.20, halation: 0.12, bloom: 0.30, vignette: 0.15, skin: 0, neutral: 0)),
        Preset(match: ["delta 3200", "tmax 3200", "t max 3200", "p3200"], nickname: "粗颗粒黑白", category: .blackWhite,
               values: make(strength: 1.0, grain: 0.80, grainSize: 1.45, halation: 0.12, bloom: 0.35, vignette: 0.15, skin: 0, neutral: 0)),
    ]

    static let slideKeywords = ["velvia", "provia", "astia", "sensia", "ektachrome", "kodachrome",
                                "elite chrome", "chrome", "slide", "reversal", "e6", "反转"]

    static let blackWhiteKeywords = ["tri x", "trix", "hp5", "fp4", "pan f", "panf", "ilford", "delta",
                                     "tmax", "t max", "neopan", "acros", "fomapan", "agfapan", "bw", "b w",
                                     "mono", "monochrome", "黑白"]

    static let fallbackNegative = make(strength: 0.85, grain: 0.30, grainSize: 1.0, halation: 0.32, bloom: 0.30, vignette: 0.12)
    static let fallbackSlide = make(strength: 0.85, grain: 0.15, grainSize: 0.85, halation: 0.12, bloom: 0.18, vignette: 0.12)
    static let fallbackBlackWhite = make(strength: 1.0, grain: 0.50, grainSize: 1.15, halation: 0.12, bloom: 0.30, vignette: 0.15, skin: 0, neutral: 0)
    /// 导入的 LUT（文件名也没匹配上时）
    static let fallbackImported = make(strength: 0.85, grain: 0.20, grainSize: 1.0, halation: 0.20, bloom: 0.20, vignette: 0.08)

    // MARK: - 匹配逻辑（一般不需要改）

    static func normalize(_ name: String) -> String {
        let lowered = name.lowercased()
            .replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
        return lowered.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
    }

    private static func contains(_ normalized: String, _ keyword: String) -> Bool {
        (" " + normalized + " ").contains(" " + keyword + " ")
    }

    /// 根据文件名（和是否黑白 LUT）决定分类与默认参数
    static func resolve(fileName: String, isMonochrome: Bool)
        -> (category: StyleCategory, values: StyleAdjustments, nickname: String?) {
        let n = normalize(fileName)
        for p in presets where p.match.contains(where: { contains(n, $0) }) {
            if isMonochrome && p.category != .blackWhite {
                return (.blackWhite, fallbackBlackWhite, nil)
            }
            return (p.category, p.values, p.nickname)
        }
        if isMonochrome || blackWhiteKeywords.contains(where: { contains(n, $0) }) {
            return (.blackWhite, fallbackBlackWhite, nil)
        }
        if slideKeywords.contains(where: { contains(n, $0) }) {
            return (.slide, fallbackSlide, nil)
        }
        return (.negative, fallbackNegative, nil)
    }
}
