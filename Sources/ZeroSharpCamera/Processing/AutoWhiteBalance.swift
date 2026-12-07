import Foundation
import simd

/// 自动白平衡校正（本 App 自己的算法，不用系统的 AWB 结果以外的任何苹果处理）。
///
/// 背景：Bayer RAW 的“拍摄时白平衡”来自系统自动白平衡。苹果为了保留氛围，在室内暖光、阴天等场景会故意
/// 留一点色偏，所以照片常常看起来偏黄（色温“偏高”的感觉）。这里在场景线性数据上做一次温和的二次校正：
///
///  1. 只看“接近中性”的像素：迭代地寻找灰色像素（白墙、灰路面、云……），离中性越远权重越小，
///     所以大片草地、天空、夕阳这类本身有颜色的区域几乎不参与，不会被“洗白”；
///  2. 排除过曝和太暗（噪声大）的像素，亮一些的像素权重更大；
///  3. 中性像素太少（找不到可靠的灰色）时不校正；
///  4. 只做部分校正（强度可调，默认 70%），并且限制最大校正量，保留一点光线本来的氛围；
///  5. 结果是一组全局 RGB 增益（只乘在线性数据上，亮度不变），不做任何局部处理。
///
/// 取景框和成片用同一个函数，所以两边的白平衡一致。
enum AutoWhiteBalance {
    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素（小图即可）
    ///   - whiteLevel: 传感器（或视频）白点
    ///   - strength: 0 = 不校正（完全用拍摄时白平衡），1 = 校正到中性
    /// - Returns: 亮度不变的 RGB 增益；样本不足时返回 (1,1,1)
    static func compute(rgba: [Float], whiteLevel: Float, strength: Float) -> SIMD3<Float> {
        let identity = SIMD3<Float>(1, 1, 1)
        let n = rgba.count / 4
        guard n >= 64, strength > 0.001 else { return identity }

        let lumaW = SIMD3<Float>(0.2289746, 0.6917385, 0.0792869)   // Display P3 线性亮度
        var pixels: [SIMD3<Float>] = []
        var weights: [Float] = []
        pixels.reserveCapacity(n)
        weights.reserveCapacity(n)
        let clip = whiteLevel * 0.95
        let dark = whiteLevel * 0.004
        for i in 0..<n {
            let p = SIMD3<Float>(rgba[4 * i], rgba[4 * i + 1], rgba[4 * i + 2])
            guard p.min() > 0, p.max() < clip else { continue }
            let y = simd_dot(p, lumaW)
            guard y > dark else { continue }
            pixels.append(p)
            weights.append(sqrtf(y / whiteLevel))   // 亮的像素噪声小，更可信
        }
        guard pixels.count >= 64 else { return identity }
        let totalWeight = weights.reduce(0, +)

        // 迭代寻找灰色：估计光源颜色 e（以绿色为 1）
        var e = SIMD3<Float>(1, 1, 1)
        var coverage: Float = 0
        for sigma in [Float(0.20), 0.14, 0.10] {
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
            guard wsum > 0 else { return identity }
            let est = sum / wsum
            e = SIMD3<Float>(est.x / est.y, 1, est.z / est.y)
            coverage = wsum / max(totalWeight, 1e-6)
        }
        // 灰色像素太少：不可信，不校正
        guard coverage > 0.04 else { return identity }

        // 部分校正 + 限幅（log2 域，最多约 ±0.6 档）
        let maxStops: Float = 0.6
        var lr = log2f(1 / e.x)
        var lb = log2f(1 / e.z)
        lr = min(max(lr, -maxStops), maxStops) * strength
        lb = min(max(lb, -maxStops), maxStops) * strength
        var g = SIMD3<Float>(exp2f(lr), 1, exp2f(lb))
        g /= simd_dot(g, lumaW)          // 保持亮度
        return g
    }
}
