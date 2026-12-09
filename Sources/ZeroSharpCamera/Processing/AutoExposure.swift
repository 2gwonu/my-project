import Foundation

/// 自动亮度：只做一个全局曝光增益（不做 HDR、不做局部色调映射）。
///
/// 测光 = 两种测光的折中，再加高光保护：
///  · 中间调测光：让亮度中位数落在 18% 中灰；
///  · 胶片相机的中央重点平均测光（画面中央约 60% 直径的圆占 60% 权重，按线性亮度平均，
///    测光表标定 K = 12.5，平均亮度落在约 12.5%）。平均值会被亮的地方拉高，
///    所以画面里有白墙、白床单、天空时整体会暗一些，深色衣服占满画面时也不会被提成灰色——胶片相机的感觉。
///    只在它比中间调测光更暗时折中一半（不会因为它把照片提亮）；
///    灯管、投影幕、窗户这类到顶的光源不算进平均，每个像素最多按“中位数 + 2 档”计——
///    否则几块灯管就能把整张照片压暗（真的测光表也有这个毛病，矩阵测光就是为了解决它）；
///  · 但不会比“保住高光所需”再暗 0.25 档以上（白墙、白床单不会被压成灰色）。
///
/// 低调场景（夜景）判断用的是“场景本来的亮度”：拍摄时为保高光 / 宽容度故意少曝的部分（captureOffset）先加回来，
/// 不然室内少曝 1.5 档的照片会被误当成暗场景、再多压暗一点。
///
/// 高光规则：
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
    /// 胶片相机中央重点测光：权重的折中比例、标定亮度、最多比保高光所需再暗多少
    static let filmMeterMix: Float = 0.5
    static let filmMeterTarget: Float = 0.125
    static let filmMeterFloor: Float = 0.25
    /// 中央重点测光里每个像素最多按“中位数 + 2 档”计
    static let filmMeterCapStops: Float = 2

    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素（小图即可）
    ///   - width / height: 小图尺寸（中央重点测光用；和像素数对不上时按全画面平均）
    ///   - whiteLevel: 增益前的传感器（或视频）白点
    ///   - contrast: 色调曲线指数
    ///   - captureOffset: 拍摄时故意少曝的量（EV，≤ 0：高光保护 + 宽容度预留）
    /// - Returns: 全局曝光（EV），nil 表示样本不足
    static func compute(rgba: [Float], width: Int, height: Int, whiteLevel: Float, contrast: Float,
                        captureOffset: Float = 0) -> Float? {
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

        // 中央重点平均（光源不算，每个像素最多按中位数 + 2 档）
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

        // 低调场景适度保留暗的氛围（按场景本来的亮度判断，拍摄时故意少曝的部分先加回来）
        let sceneMedian = median * exp2f(-min(captureOffset, 0))
        let darkness = min(max(powf(sceneMedian / 0.02, 0.25), 0.6), 1.0)
        let midTarget: Float = 0.18 * darkness   // 标准 18% 中灰
        let evMid = log2f(midTarget / max(median, 1e-6))
        let evFilm = log2f(filmMeterTarget * darkness / max(centerWeighted, 1e-6))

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
            // 已有到顶的地方：以中间调为准；只有大面积“还没到顶的亮区”才允许压暗（最多 1.5 档）
            evHighlight = min(max(evHi, evMid - 1.5 * largeBright), evMid)
        } else {
            // 小亮点最多为它暗 1/3 档；大面积亮区最多 1.5 档
            let lower = evMid - (1.0 / 3.0 + (1.5 - 1.0 / 3.0) * largeBright)
            evHighlight = min(max(evHi, lower), evMid + 0.5)
        }
        // 测光：中间调测光与胶片相机中央重点测光折中（只往暗的方向）
        let metered = evMid - filmMeterMix * max(evMid - evFilm, 0)
        var ev = min(metered, evHighlight)
        // 不比“保住高光所需”再暗太多
        ev = max(ev, min(evHighlight, evMid) - filmMeterFloor)
        return min(max(ev, -3), 5)
    }
}
