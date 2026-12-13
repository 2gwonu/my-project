import Foundation

/// 相机现场拍摄时，设备已按用户 EV 测光。旧照片和导入的 DNG 未必用过相机自动测光。
struct LiveMetering {
    let enabled: Bool
    let spot: Bool
    let manual: Bool

    var automatic: Bool { enabled && !manual && !spot }

    /// 点测光保留设备对选点的判断，只用固定的成片偏移。手动曝光完全交给用户。
    func pipelineBias(_ userEV: Float) -> Float {
        guard enabled && !manual else { return 0 }
        return spot ? -1.0 / 3 : userEV
    }

    /// 只补回用户 EV 之外、设备范围内实际能设置的预留量。
    static func effectiveReserve(userEV: Float, requested: Float, range: ClosedRange<Float>) -> Float {
        let user = min(max(userEV, range.lowerBound), range.upperBound)
        let total = min(max(userEV + requested, range.lowerBound), range.upperBound)
        return min(total - user, 0)
    }

    /// 先换算到同一颗镜头正常拍摄的刻度。用户 EV 已在设备上生效，
    /// candidate 是按画面重新测光的结果，需要加回用户 EV 后才能与设备比较。
    /// 以连续测光为主，整体测光只参与三分之一。保留原有的高光和暗部噪声上限。
    static func correction(candidate: Float, baseline: Float, reserve: Float, userEV: Float,
                           frameEV100: Float? = nil) -> Float {
        let reference = baseline - min(reserve, 0)
        let delta = candidate + userEV - reference
        var trim = min(delta, min(-1.0 / 6, (delta - 1) / 3))
        if let frameEV100, frameEV100.isFinite {
            // ISO、快门、光圈算出的 EV100 随拍摄补偿反向变化，先还原到系统测光基准。
            // 暗室里自动测光容易把中间调抬到日光水平。极暗、强逆光和已压暗的画面逐渐退出。
            let scene = frameEV100 + userEV + min(reserve, 0)
            let indoor = ColorMath.smoothstep(1, 4, scene) * (1 - ColorMath.smoothstep(6, 10, scene))
            let weight = ColorMath.smoothstep(-0.8, -0.25, trim)
            trim -= 0.25 * indoor * weight
        }
        // ImagePipeline 最后会加 userEV，所以此处先扣掉，避免重复。
        return reference + trim - userEV
    }
}

/// 自动亮度：只做一个全局曝光增益（不做 HDR、不做局部色调映射）。
///
/// 参数是用专业数据标定的：MIT-Adobe FiveK 数据集（5000 张单反 RAW，每张有 5 位专业修图师在 Lightroom 里调好的成品）
/// 里抽 318 张，让自动亮度冲出来的明暗尽量接近修图师的平均选择，并用 5 折交叉验证（调参和检验用不同的照片）防止过拟合。
/// 结果：平均相差 0.48 档，和修图师彼此之间的分歧（0.48 档）相同；相差超过 1 档的照片从 22% 降到 9%。
///
/// 测光：
///  1. **场景绝对亮度**（专业相机矩阵测光的核心）：由快门、ISO、光圈算出拍摄的 EV100，
///     再加上画面亮度中位数，就是场景本来有多亮。修图师会保留这个“本来的明暗”：
///     雪地、晴天要比中灰亮（数据里平均 +0.5 档），夜景、昏暗室内要比中灰暗（平均 −1.4 档）。
///     所以中灰目标按绝对亮度偏移：偏移 = −0.5 + 0.14 × 绝对亮度（档），限制在 −2.4 … +1.5。
///     iPhone 和单反的 RAW 数据刻度经 raw.pixls.us 的 iPhone 原片核对，基本一致（相差约 0.1 档）。
///     没有曝光参数时（比如导入的参考图）退回旧办法：只按画面亮度判断暗场景。
///  2. 中间调测光：亮度中位数附近的对数均值落在（偏移后的）18% 中灰；
///  3. 胶片相机的中央重点平均测光（中央约 60% 直径的圆占 60% 权重，线性亮度平均，标定 12%）：
///     平均值会被白墙、天空拉高，深色衣服占满画面时也不会被提成灰色。只往暗的方向折中（权重 0.8）；
///     到顶的光源（灯管、投影、窗户）不算，每个像素最多按“中位数 + 3.5 档”计；
///     不比“保住高光所需”再暗 0.4 档以上。
///
/// 高光：
///  · 让（没到顶的）第 99.5 百分位落在约 90% 白；
///  · 小亮点最多为它压暗 0.8 档，大面积亮区（占 3% 起、20% 完全生效）最多 2.5 档；
///  · 最多比中间调正好亮 0.3 档；
///  · 零星截断的光源逐渐退出测光，大面积接近白点的表面仍参与测光；
///    但暗场景（绝对亮度 3 档以下）逐渐改回按到顶值照样保护高光（0 档以下完全保护），
///    免得同一个场景因为拍摄时高光刚好到顶而亮一档（暗室拍屏幕）。
/// 白色锚定（见 WhiteAnchor）：画面里有大片平整、接近中性的白色表面（白墙、白柜门）、并且是被灯光或日光照亮的，
/// 按环境亮度提到约 176–215/255，不超过保住高光所需的曝光。
/// 最终限制在 −3 … +5 EV。
enum AutoExposure {
    static let filmMeterMix: Float = 0.8
    static let filmMeterTarget: Float = 0.12
    static let filmMeterFloor: Float = 0.4
    static let filmMeterCapStops: Float = 3.5
    static let smallHighlightStops: Float = 0.8
    static let largeHighlightStops: Float = 2.5
    static let maxAboveMid: Float = 0.3
    /// 中灰目标按场景绝对亮度的偏移：offset = a + b × 绝对亮度，限制在 [lo, hi]
    static let keyA: Float = -0.5
    static let keyB: Float = 0.14
    static let keyRange: ClosedRange<Float> = -2.4...1.5
    /// 亮处保护关时的偏移（2026-12-11 用 FiveK 312 张重新标定）：关掉保护后去掉了胶片测光的往暗折中，
    /// 没有窗户、灯的普通照片也比修图师平均亮 0.6 档（你实拍也说“整张比眼睛看到的亮”）。
    /// 选 a、b 让这类照片回到和“开”一样亮（中位相差 −0.02 档），有大片亮处的照片仍比“开”亮约 0.7 档。
    static let keyAOff: Float = -0.9
    static let keyBOff: Float = 0.10
    /// 暗场景里高光已截断时，仍按“到顶值”保护高光的比例和生效的绝对亮度范围（档），见 compute
    static var darkClipMix: Float = 1.0
    static let darkClipRange: ClosedRange<Float> = 0...3

    /// 拍摄的 EV100 = log2(N² / t) − log2(ISO / 100)
    static func ev100(iso: Float, exposureTime t: Float, fNumber n: Float) -> Float? {
        guard iso > 0, t > 0, n > 0 else { return nil }
        let v = log2f(n * n / t) - log2f(iso / 100)
        return v.isFinite ? v : nil
    }

    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素（小图即可）
    ///   - width / height: 小图尺寸（中央重点测光用；和像素数对不上时按全画面平均）
    ///   - whiteLevel: 增益前的传感器（或视频）白点
    ///   - contrast: 色调曲线指数
    ///   - frameEV100: 这批数据拍摄时的 EV100（快门、ISO、光圈）；nil = 不知道
    ///   - captureOffset: 拍摄时故意少曝的量（EV，≤ 0）；只在不知道 EV100 时用来判断暗场景
    ///   - iso: 拍摄 ISO；等效 ISO（含冲洗提亮）超过 LowLight.isoCeiling 时不再提亮（暗处保持暗，见 LowLight）
    ///   - normalEV: 曝光正常时这条处理链的提亮量（RAW 用 LowLight.rawNormalEV，取景视频为 0）
    ///   - protectBrightAreas: 亮处保护（设置里的开关，默认开）。关 = 只按中间调测光：
    ///     不为窗户、灯、天空、屏幕这些亮处把整张照片压暗（这些地方会更容易变成一片白）。
    ///     开 = 下面“胶片测光”和“高光”两节的全部做法（专业修图师的习惯，见 README）。
    /// - Returns: 全局曝光（EV），nil 表示样本不足
    static func compute(rgba: [Float], width: Int, height: Int, whiteLevel: Float, contrast: Float,
                        frameEV100: Float? = nil, captureOffset: Float = 0, iso: Float? = nil,
                        normalEV: Float = 0, protectBrightAreas: Bool = true) -> Float? {
        let n = rgba.count / 4
        guard n >= 16 else { return nil }
        let useCenter = width > 0 && height > 0 && width * height == n
        var meterY = [Float]()            // 中央重点测光用：没到顶的像素亮度；中央的记为负数
        meterY.reserveCapacity(n)

        var lum = [Float]()
        var unclippedLum = [Float]()      // 没到顶的像素（到顶的地方数据已经没了，压暗也救不回来）
        lum.reserveCapacity(n)
        unclippedLum.reserveCapacity(n)
        var nearWhite = 0
        var vivid = 0
        var clippedMeter = [Float]()
        let clipThreshold = whiteLevel * 0.97
        for i in 0..<n {
            let r = rgba[4 * i], g = rgba[4 * i + 1], b = rgba[4 * i + 2]
            let y = max(0.2289746 * r + 0.6917385 * g + 0.0792869 * b, 1e-6)
            let peak = max(r, g, b)
            if min(r, g, b) < 0.55 * peak { vivid += 1 }
            else if y >= whiteLevel * 0.75 { nearWhite += 1 }
            lum.append(y)
            // 中央重点：画面中央的椭圆（直径约 60%）
            var inCenter = false
            if useCenter {
                let px = (Float(i % width) + 0.5) / Float(width) * 2 - 1
                let py = (Float(i / width) + 0.5) / Float(height) * 2 - 1
                inCenter = px * px + py * py <= 0.36
            }
            let signed = inCenter ? -y : y
            if peak < clipThreshold {
                meterY.append(signed)
                unclippedLum.append(y)
            } else {
                clippedMeter.append(signed)
            }
        }
        lum.sort()
        unclippedLum.sort()

        // 在档数域对分位点附近的小段取平均，避免构图微移时从黑碗突然跳到亮桌面。
        func band(_ list: [Float], _ lo: Float, _ hi: Float) -> Float {
            guard !list.isEmpty else { return whiteLevel }
            let start = min(list.count - 1, Int(Float(list.count) * lo))
            let end = min(list.count, max(start + 1, Int((Float(list.count) * hi).rounded())))
            var sum: Double = 0
            for i in start..<end { sum += Double(log2f(list[i])) }
            return exp2f(Float(sum / Double(end - start)))
        }
        func percentile(_ list: [Float], _ p: Float) -> Float {
            guard !list.isEmpty else { return 1e-6 }
            return list[Int((p * Float(list.count - 1)).rounded())]
        }
        // 连续的明暗渐变仍用标定的中位数。中间两组明暗明显分开时才展宽采样。
        let split = ColorMath.smoothstep(1.3, 2, log2f(percentile(lum, 0.55) / percentile(lum, 0.45)))
        var median = percentile(lum, 0.5)
        if split > 0 {
            median *= exp2f(split * log2f(band(lum, 0.45, 0.55) / median))
        }
        // 大块白色表面刚好跨过截断线时不能从统计里消失。零星灯点仍排除。
        // 暗室的发光屏幕和高饱和场景的单通道溢出不能按反光白桌面测光。
        let ambient = frameEV100.flatMap { $0.isFinite ? $0 : nil }.map { ColorMath.smoothstep(0, 3, log2f(median / whiteLevel) + $0) } ?? 1
        let neutral = 1 - ColorMath.smoothstep(0.30, 0.45, Float(vivid) / Float(n))
        let surface = ambient * neutral * ColorMath.smoothstep(0.01, 0.04, Float(nearWhite) / Float(n))
        let clipMix = ColorMath.smoothstep(0.002, 0.005, Float(clippedMeter.count) / Float(n))
            * (protectBrightAreas ? 1 - surface : 1)

        // 中央重点平均（光源不算，每个像素最多按中位数 + 3.5 档）
        let cap = median * exp2f(filmMeterCapStops)
        var centerSum: Float = 0, centerCount: Float = 0
        var outerSum: Float = 0, outerCount: Float = 0
        for v in meterY {
            if v < 0 { centerSum += min(-v, cap); centerCount += 1 } else { outerSum += min(v, cap); outerCount += 1 }
        }
        if surface > 0 {
            for v in clippedMeter {
                if v < 0 { centerSum += surface * min(-v, cap); centerCount += surface }
                else { outerSum += surface * min(v, cap); outerCount += surface }
            }
        }
        let centerWeighted: Float
        if centerCount > 0 && outerCount > 0 {
            centerWeighted = 0.6 * centerSum / centerCount + 0.4 * outerSum / outerCount
        } else if centerCount + outerCount > 0 {
            centerWeighted = (centerSum + outerSum) / (centerCount + outerCount)
        } else {
            centerWeighted = median
        }

        // 中灰目标：按场景绝对亮度偏移（知道 EV100 时）；不知道时退回只按画面亮度判断暗场景
        var darkness: Float = 1
        var keyOffset: Float = 0
        var darkClipProtect: Float?
        if let ev100 = frameEV100, ev100.isFinite {
            let absolute = log2f(max(median / whiteLevel, 1e-6)) + ev100
            let (ka, kb) = protectBrightAreas ? (keyA, keyB) : (keyAOff, keyBOff)
            keyOffset = min(max(ka + kb * absolute, keyRange.lowerBound), keyRange.upperBound)
            darkClipProtect = darkClipMix * (1 - ColorMath.smoothstep(darkClipRange.lowerBound, darkClipRange.upperBound, absolute))
        } else {
            let sceneMedian = median * exp2f(-min(captureOffset, 0))
            darkness = min(max(powf(sceneMedian / 0.02, 0.25), 0.6), 1.0)
        }
        let evMid = log2f(0.18 * darkness / max(median, 1e-6)) + keyOffset
        let evFilm = log2f(filmMeterTarget * darkness / max(centerWeighted, 1e-6)) + keyOffset

        // 大面积亮区：按“中间调正好”的曝光，没到顶、但会落进肩部最上面（sRGB 0.88 以上，几乎没有层次）的面积
        let gMid = exp2f(evMid)
        let sHi = ToneCurve(contrast: contrast, white: whiteLevel * gMid)
            .scene(forDisplay: ColorMath.srgbToLinear(0.88)) / gMid
        func brightShare(_ list: [Float]) -> Float {
            let first = list.firstIndex { $0 >= sHi } ?? list.count
            return ColorMath.smoothstep(0.03, 0.20, Float(list.count - first) / Float(n))
        }
        let largeBright = brightShare(unclippedLum)

        // 让第 99.5 百分位落在约 90% 白所需的曝光
        let target = ColorMath.srgbToLinear(0.90)
        func evFor(_ p995: Float) -> Float {
            var e: Float = -4
            while e <= 8 {
                let g = exp2f(e)
                if ToneCurve(contrast: contrast, white: whiteLevel * g).display(p995 * g) >= target { return e }
                e += 1.0 / 32.0
            }
            return 8
        }
        let fullHi = evFor(percentile(lum, 0.995))
        let clearHi = clipMix > 0 ? evFor(percentile(unclippedLum, 0.995)) : fullHi
        let evHi = fullHi + clipMix * (clearHi - fullHi)

        // 没截断时的高光上限：小亮点最多压暗 0.8 档，大面积亮区最多 2.5 档，最多比中间调亮 0.3 档
        func openHighlight(evHi: Float, largeBright: Float) -> Float {
            let lower = evMid - (smallHighlightStops + (largeHighlightStops - smallHighlightStops) * largeBright)
            return min(max(evHi, lower), evMid + maxAboveMid)
        }
        // 测光：中间调测光与胶片相机中央重点测光折中（只往暗的方向），不比“保住高光所需”再暗太多
        let metered = evMid - filmMeterMix * max(evMid - evFilm, 0)
        func finish(_ evHighlight: Float) -> Float {
            max(min(metered, evHighlight), min(evHighlight, evMid) - filmMeterFloor)
        }

        var ev: Float
        if !protectBrightAreas {
            ev = evMid + (1 - clipMix) * min(max(fullHi - evMid, 0), maxAboveMid)
        } else {
            let full = finish(openHighlight(evHi: fullHi, largeBright: brightShare(lum)))
            let clear = finish(min(max(clearHi, evMid - largeHighlightStops * largeBright), evMid))
            // 暗室屏幕仍按全幅保护，避免白字刚到顶时背景突然发灰。
            ev = full + clipMix * (1 - (darkClipProtect ?? 0)) * (clear - full)
        }
        let beforeWhite = ev
        // 白色锚定：大片白色表面（白墙、白柜门）拍成白的，不是灰的（见 WhiteAnchor）
        // （亮处保护关时，白墙提亮也不再为了亮处让步，只受“最多提亮 1.5 档”限制）
        ev = WhiteAnchor.lifted(ev: ev, evHi: protectBrightAreas ? evHi : 8,
                                result: WhiteAnchor.find(rgba: rgba, width: width, height: height, whiteLevel: whiteLevel),
                                whiteLevel: whiteLevel, contrast: contrast,
                                frameEV100: frameEV100, normalEV: normalEV)
        // 暗处保持暗：噪点大（等效 ISO 超过上限）时不硬拉亮度
        ev = LowLight.limited(ev: ev, iso: iso, normalEV: normalEV)
        // 在自动冲洗末端回收中间调，取景与 RAW 共用。单独保留用户的 EV 补偿。
        // 按预计输出的线性亮度判断，避免把拍摄时的高光预留再扣一次。
        let gain = exp2f(ev)
        let mid = median * gain
        let strength = ColorMath.smoothstep(0.05, 0.16, mid)
            * (1 - ColorMath.smoothstep(0.32, 0.55, mid))
        // 深阴影多、强逆光或传感器已有大片截断时，优先保留主体亮度。
        // 对暗部占比做软计数，避免黑衣、黑碗刚好跨过阈值时亮度跳变。
        var shadows: Float = 0
        for y in lum {
            let level = y * gain
            if level >= 0.025 { break }
            shadows += 1 - ColorMath.smoothstep(0.005, 0.025, level)
        }
        let shadowGuard = ColorMath.smoothstep(0.02, 0.12, shadows / Float(n))
        let clipGuard = ColorMath.smoothstep(0.03, 0.10, Float(clippedMeter.count) / Float(n))
        let whiteGuard = ColorMath.smoothstep(0, 0.5, ev - beforeWhite)
        ev -= strength * (1 - max(shadowGuard, clipGuard)) * (1 - 0.8 * whiteGuard) / 3
        return min(max(ev, -3), 5)
    }
}
