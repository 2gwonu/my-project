import Foundation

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
///  2. 中间调测光：亮度中位数落在（偏移后的）18% 中灰；
///  3. 胶片相机的中央重点平均测光（中央约 60% 直径的圆占 60% 权重，线性亮度平均，标定 12%）：
///     平均值会被白墙、天空拉高，深色衣服占满画面时也不会被提成灰色。只往暗的方向折中（权重 0.8）；
///     到顶的光源（灯管、投影、窗户）不算，每个像素最多按“中位数 + 3.5 档”计；
///     不比“保住高光所需”再暗 0.4 档以上。
///
/// 高光：
///  · 让（没到顶的）第 99.5 百分位落在约 90% 白；
///  · 小亮点最多为它压暗 0.8 档，大面积亮区（占 3% 起、20% 完全生效）最多 2.5 档；
///  · 最多比中间调正好亮 0.3 档；
///  · 高光已被传感器截断（> 0.3%）时以中间调为准，只有还没到顶的大面积亮区才允许压暗。
/// 白色锚定（见 WhiteAnchor）：画面里有大片平整、接近中性的白色表面（白墙、白柜门）、并且是被灯光或日光照亮的，
/// 就把它提到约 200/255（不超过保住高光所需的曝光，最多提亮 1.5 档）——反射式测光会把白色房间拍灰，人眼看到的是白的。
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
    /// - Returns: 全局曝光（EV），nil 表示样本不足
    static func compute(rgba: [Float], width: Int, height: Int, whiteLevel: Float, contrast: Float,
                        frameEV100: Float? = nil, captureOffset: Float = 0, iso: Float? = nil,
                        normalEV: Float = 0) -> Float? {
        let n = rgba.count / 4
        guard n >= 16 else { return nil }
        let useCenter = width > 0 && height > 0 && width * height == n
        var meterY = [Float]()            // 中央重点测光用：没到顶的像素亮度；中央的记为负数
        meterY.reserveCapacity(n)

        var lum = [Float]()
        var unclippedLum = [Float]()      // 没到顶的像素（到顶的地方数据已经没了，压暗也救不回来）
        lum.reserveCapacity(n)
        unclippedLum.reserveCapacity(n)
        var clipped = 0
        let clipThreshold = whiteLevel * 0.97
        for i in 0..<n {
            let r = rgba[4 * i], g = rgba[4 * i + 1], b = rgba[4 * i + 2]
            let y = max(0.2289746 * r + 0.6917385 * g + 0.0792869 * b, 1e-6)
            if max(r, max(g, b)) >= clipThreshold {
                clipped += 1
            } else {
                unclippedLum.append(y)
            }
            lum.append(y)
            // 中央重点：画面中央的椭圆（直径约 60%）
            if max(r, max(g, b)) < clipThreshold {
                var inCenter = false
                if useCenter {
                    let px = (Float(i % width) + 0.5) / Float(width) * 2 - 1
                    let py = (Float(i / width) + 0.5) / Float(height) * 2 - 1
                    inCenter = px * px + py * py <= 0.36
                }
                meterY.append(inCenter ? -y : y)
            }
        }
        lum.sort()
        unclippedLum.sort()

        func percentile(_ list: [Float], _ p: Float) -> Float {
            guard !list.isEmpty else { return 1e-6 }
            let idx = Int((p * Float(list.count - 1)).rounded())
            return list[min(max(idx, 0), list.count - 1)]
        }

        let median = percentile(lum, 0.5)
        let isClipped = Float(clipped) / Float(n) > 0.003

        // 中央重点平均（光源不算，每个像素最多按中位数 + 3.5 档）
        let cap = median * exp2f(filmMeterCapStops)
        var centerSum: Float = 0, centerCount: Float = 0
        var outerSum: Float = 0, outerCount: Float = 0
        for v in meterY {
            if v < 0 { centerSum += min(-v, cap); centerCount += 1 } else { outerSum += min(v, cap); outerCount += 1 }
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
        if let ev100 = frameEV100, ev100.isFinite {
            let absolute = log2f(max(median / whiteLevel, 1e-6)) + ev100
            keyOffset = min(max(keyA + keyB * absolute, keyRange.lowerBound), keyRange.upperBound)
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
        let firstBright = unclippedLum.firstIndex { $0 >= sHi } ?? unclippedLum.count
        let brightFraction = Float(unclippedLum.count - firstBright) / Float(n)
        let largeBright = ColorMath.smoothstep(0.03, 0.20, brightFraction)

        // 让（没到顶的）第 99.5 百分位落在约 90% 白
        let p995 = percentile(isClipped ? unclippedLum : lum, 0.995)
        let target = ColorMath.srgbToLinear(0.90)
        var evHi: Float = 8
        var e: Float = -4
        while e <= 8 {
            let g = exp2f(e)
            let curve = ToneCurve(contrast: contrast, white: whiteLevel * g)
            if curve.display(p995 * g) >= target {
                evHi = e
                break
            }
            e += 1.0 / 32.0
        }

        // 高光允许的最大曝光
        var evHighlight: Float
        if isClipped {
            // 已有到顶的地方：以中间调为准；只有大面积“还没到顶的亮区”才允许压暗
            evHighlight = min(max(evHi, evMid - largeHighlightStops * largeBright), evMid)
        } else {
            let lower = evMid - (smallHighlightStops + (largeHighlightStops - smallHighlightStops) * largeBright)
            evHighlight = min(max(evHi, lower), evMid + maxAboveMid)
        }
        // 测光：中间调测光与胶片相机中央重点测光折中（只往暗的方向）
        let metered = evMid - filmMeterMix * max(evMid - evFilm, 0)
        var ev = min(metered, evHighlight)
        // 不比“保住高光所需”再暗太多
        ev = max(ev, min(evHighlight, evMid) - filmMeterFloor)
        // 白色锚定：大片白色表面（白墙、白柜门）拍成白的，不是灰的（见 WhiteAnchor）
        ev = WhiteAnchor.lifted(ev: ev, evHi: evHi,
                                result: WhiteAnchor.find(rgba: rgba, width: width, height: height, whiteLevel: whiteLevel),
                                whiteLevel: whiteLevel, contrast: contrast,
                                frameEV100: frameEV100, normalEV: normalEV)
        // 暗处保持暗：噪点大（等效 ISO 超过上限）时不硬拉亮度
        ev = LowLight.limited(ev: ev, iso: iso, normalEV: normalEV)
        return min(max(ev, -3), 5)
    }
}
