import Foundation

/// 自动亮度：只做一个全局曝光增益（不做 HDR、不做局部色调映射）。
///
/// 规则：
///  1. 让第 99.5 百分位亮度经过色调曲线后落在约 90% 白（sRGB 编码 0.90）；
///  2. 同时让中间调（中位数）保持正常：结果最多比“中间调正好落在中灰”暗 1/3 EV、亮 1 EV。
///     不允许为了把高光放到 90% 白而把整张照片压暗——高光交给色调曲线的柔和肩部去过渡
///     （配合高光优先测光：RAW 里高光没过曝，曲线会把它们平滑地压到白色以下，照片不会变暗）；
///  3. 如果高光已经被传感器截断（过曝面积 > 0.3%），99.5 百分位不可信，改为以中间调为准，
///     传感器白点会通过色调曲线映射为白色，不会出现灰色的“死白”；
///  4. 很暗的场景（夜景）中灰目标会适当降低，保留一点低调氛围（但不会太暗）；
///  5. 最终限制在 -3…+5 EV。
enum AutoExposure {
    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素（小图即可）
    ///   - whiteLevel: 增益前的传感器（或视频）白点
    ///   - contrast: 色调曲线指数
    /// - Returns: 全局曝光（EV），nil 表示样本不足
    static func compute(rgba: [Float], whiteLevel: Float, contrast: Float) -> Float? {
        let n = rgba.count / 4
        guard n >= 16 else { return nil }

        var lum = [Float]()
        lum.reserveCapacity(n)
        var clipped = 0
        let clipThreshold = whiteLevel * 0.97
        for i in 0..<n {
            let r = rgba[4 * i], g = rgba[4 * i + 1], b = rgba[4 * i + 2]
            let y = 0.2289746 * r + 0.6917385 * g + 0.0792869 * b
            if max(r, max(g, b)) >= clipThreshold { clipped += 1 }
            lum.append(max(y, 1e-6))
        }
        lum.sort()

        func percentile(_ p: Float) -> Float {
            let idx = Int((p * Float(n - 1)).rounded())
            return lum[min(max(idx, 0), n - 1)]
        }

        let median = percentile(0.5)
        let p995 = percentile(0.995)
        let isClipped = Float(clipped) / Float(n) > 0.003

        // 低调场景适度保留暗的氛围
        let darkness = min(max(powf(median / 0.02, 0.25), 0.6), 1.0)
        let midTarget: Float = 0.19 * darkness
        let evMid = log2f(midTarget / max(median, 1e-6))

        var ev: Float
        if isClipped {
            ev = evMid
        } else {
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
            ev = min(max(evHi, evMid - 1.0 / 3.0), evMid + 1.0)
        }
        return min(max(ev, -3), 5)
    }
}
