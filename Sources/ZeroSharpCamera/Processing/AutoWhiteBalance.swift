import Foundation
import simd

/// 自动白平衡校正（本 App 自己的算法，只做一组全局增益）。
///
/// 背景：Bayer RAW 的“拍摄时白平衡”来自系统自动白平衡。苹果为了保留氛围，在室内暖光、阴天等场景会故意
/// 留一点色偏，所以照片常常偏黄。这里在场景线性数据上做一次温和的二次校正：
///
///  1. 找灰：迭代地寻找“接近中性”的像素（白墙、灰路面、云、纸……）。离中性越远权重越小，
///     所以大片草地、天空、夕阳这类本身有颜色的区域几乎不参与，不会被“洗白”；
///     排除过曝和太暗（噪声大）的像素，亮一些的像素权重更大。
///  2. 可信度：灰色像素占比越高越可信。可信度低时校正量平滑地减小到 0（不是一刀切），
///     这样取景框里移动镜头时不会忽然跳色。
///  3. 分两个方向处理色偏：
///     · 色温方向（蓝 ↔ 黄）：真实光源的偏色几乎都在这个方向上，正常校正，最多约 ±0.6 档；
///     · 色调方向（绿 ↔ 品红）：多半是环境反光（草地、彩色墙），误判时最难看，只做很少的校正（最多 ±0.15 档）。
///  4. 只做部分校正（强度可调，默认 70%），保留一点光线本来的氛围。
///  5. 结果是一组全局 RGB 增益（只乘在线性数据上，亮度不变），不做任何局部处理。
///
/// 取景框和成片用同一个函数。
enum AutoWhiteBalance {
    struct Estimate {
        /// 亮度不变的 RGB 增益（线性 Display P3）
        var gains: SIMD3<Float>
        /// 0…1：找到的灰色像素是否足够可信
        var confidence: Float
    }

    static let identity = SIMD3<Float>(1, 1, 1)

    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素（小图即可）
    ///   - whiteLevel: 传感器（或视频）白点
    ///   - strength: 0 = 不校正（完全用拍摄时白平衡），1 = 校正到中性
    static func compute(rgba: [Float], whiteLevel: Float, strength: Float) -> SIMD3<Float> {
        estimate(rgba: rgba, whiteLevel: whiteLevel, strength: strength).gains
    }

    static func estimate(rgba: [Float], whiteLevel: Float, strength: Float) -> Estimate {
        let none = Estimate(gains: identity, confidence: 0)
        let n = rgba.count / 4
        guard n >= 64, strength > 0.001 else { return none }

        let lumaW = ColorMath.lumaP3
        var pixels: [SIMD3<Float>] = []
        var weights: [Float] = []
        pixels.reserveCapacity(n)
        weights.reserveCapacity(n)
        let clip = whiteLevel * 0.95
        let dark = whiteLevel * 0.004
        for i in 0..<n {
            let p = SIMD3<Float>(rgba[4 * i], rgba[4 * i + 1], rgba[4 * i + 2])
            guard p.min() > 0, p.max() < clip else { continue }   // 过曝（某个通道到顶）的像素颜色不可信
            let y = simd_dot(p, lumaW)
            guard y > dark else { continue }
            pixels.append(p)
            weights.append(sqrtf(y / whiteLevel))   // 亮的像素噪声小，更可信
        }
        guard pixels.count >= 64 else { return none }
        let totalWeight = weights.reduce(0, +)

        // 迭代找灰：估计光源颜色 e（以绿色为 1），每一轮以上一轮的结果为中心、范围逐步收窄
        var e = SIMD3<Float>(1, 1, 1)
        var coverage: Float = 0
        for sigma in [Float(0.22), 0.15, 0.10] {
            let inv2s2 = 1 / (2 * sigma * sigma)
            var sum = SIMD3<Float>(0, 0, 0)
            var wsum: Float = 0
            for (k, p) in pixels.enumerated() {
                let q = p / e
                let rg = logf(q.x / q.y)
                let bg = logf(q.z / q.y)
                let w = weights[k] * expf(-(rg * rg + bg * bg) * inv2s2)
                if w < 1e-6 { continue }
                sum += w * (p / max(p.y, 1e-6))
                wsum += w
            }
            guard wsum > 0 else { return none }
            let est = sum / wsum
            e = SIMD3<Float>(est.x / est.y, 1, est.z / est.y)
            coverage = wsum / max(totalWeight, 1e-6)
        }

        // 可信度：灰色占比 2% 以下完全不校正，10% 以上完全可信，中间平滑过渡
        let confidence = ColorMath.smoothstep(0.02, 0.10, coverage)
        guard confidence > 0.001 else { return none }

        // 需要的校正（log2）：把光源 e 拉回中性
        let cr = -log2f(e.x)
        let cb = -log2f(e.z)
        // 分解：色温方向（红升蓝降 = 变暖）与色调方向（红蓝同升 = 偏品红）
        let k = strength * confidence
        let temp = min(max((cr - cb) * 0.5, -0.6), 0.6) * k
        let tint = min(max((cr + cb) * 0.5, -0.15), 0.15) * k * 0.6
        var g = SIMD3<Float>(exp2f(temp + tint), 1, exp2f(-temp + tint))
        g /= simd_dot(g, lumaW)          // 保持亮度
        return Estimate(gains: g, confidence: confidence)
    }
}
