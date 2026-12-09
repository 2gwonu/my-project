import Foundation

/// 自动亮度：只做一个全局曝光增益（不做 HDR、不做局部色调映射）。
///
/// 规则：
///  1. 让第 99.5 百分位亮度经过色调曲线后落在约 90% 白（sRGB 编码 0.90）；
///  2. 同时让中间调（中位数）保持正常：结果最多比“中间调正好落在中灰”亮 0.5 EV
///     （以前是 1 EV：画面被深色物体占满时——深色牛仔裤、黑衣服——会被提得发灰、颜色变淡）；
///     往暗的方向，平时最多暗 1/3 EV（灯泡、反光这类小亮点交给色调曲线的肩部，不为它们压暗整张照片）；
///     但**大面积的亮区**（白墙、床单、天空、白纸，占画面 3% 起、20% 以上时完全生效）是画面的一部分，
///     允许整体最多暗 1.5 EV 把它们留在肩部以下、保住质感——专业相机矩阵测光的做法。
///     否则会出现“拍的时候保住了高光、冲洗时又被自动亮度提亮到过曝”的问题；
///  3. 如果高光已经被传感器截断（过曝面积 > 0.3%）：到顶的地方数据已经没了，压暗也救不回来，所以以中间调为准；
///     只有画面里还有大面积“没到顶的亮区”时才允许压暗（同样最多 1.5 EV），保住它们；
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

        // 低调场景适度保留暗的氛围
        let darkness = min(max(powf(median / 0.02, 0.25), 0.6), 1.0)
        let midTarget: Float = 0.18 * darkness   // 标准 18% 中灰
        let evMid = log2f(midTarget / max(median, 1e-6))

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

        var ev: Float
        if isClipped {
            // 已有到顶的地方：以中间调为准；只有大面积“还没到顶的亮区”才允许压暗（最多 1.5 档）
            ev = min(max(evHi, evMid - 1.5 * largeBright), evMid)
        } else {
            // 小亮点最多为它暗 1/3 档；大面积亮区最多 1.5 档
            let lower = evMid - (1.0 / 3.0 + (1.5 - 1.0 / 3.0) * largeBright)
            ev = min(max(evHi, lower), evMid + 0.5)
        }
        return min(max(ev, -3), 5)
    }
}
