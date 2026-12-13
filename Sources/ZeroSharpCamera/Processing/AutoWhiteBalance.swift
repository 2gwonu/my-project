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
///     · 色温方向（蓝 ↔ 黄）：只在**系统测得的光源色温低于约 4000K 的暖光**下去黄（3300K 以下完全生效，最多 0.6 档），
///       其他情况完全相信系统的白平衡，也不去蓝。
///       依据：MIT-Adobe FiveK 数据集 357 张 RAW 上 5 位专业修图师的白平衡调整——
///       相对相机自动白平衡，修图师只在暖光下往冷调（3300K 以下平均 −0.27，3300–3800K 平均 −0.21）；
///       4000K 以上平均反而略微调暖（+0.02 … +0.07）。之前的版本在这一段去黄、在高色温去蓝，都比不校正更差。
///       （“找灰”在日光附近找到的“偏色的灰”几乎都是大面积有颜色的物体：牛仔布、棕色毛衣、木地板、沙滩。）
///     · 色调方向（绿 ↔ 品红）：多半是环境反光（草地、彩色墙），误判时最难看，只做很少的校正（最多 ±0.15 档）。
///  4. 只做部分校正（强度可调，默认 70%），保留一点光线本来的氛围。
///  5. 结果是一组全局 RGB 增益（只乘在线性数据上，亮度不变），不做任何局部处理。
///
/// 取景框和成片用同一个估计函数。区别只在“怎么施加”：
///  · 取景框（视频流）：直接乘这组增益；
///  · 成片（RAW）：把同样的校正量换算成 RAW 解码的色温/色调（RAWDeveloper.solveNeutral），
///    和 Lightroom / DNG 标准调白平衡的方式一样走相机色彩矩阵，颜色换算更准；求不出来才退回增益。
enum AutoWhiteBalance {
    struct Estimate {
        /// 亮度不变的 RGB 增益（线性 Display P3）
        var gains: SIMD3<Float>
        /// 0…1：找到的灰色像素是否足够可信
        var confidence: Float
        /// 希望的变化（log2）：色温方向 = log2(R/B) 要增加多少；色调方向 = log2(√(RB)/G) 要增加多少
        var deltaTemperature: Float = 0
        var deltaTint: Float = 0
        /// 每个像素（与输入顺序一致）作为“灰色”的权重；用来在别的解码结果上测量同一批灰色像素
        var weights: [Float] = []
    }

    /// 用给定权重测量一组像素的平均中性色：(log2(R/B), log2(√(RB)/G))
    static func neutralCoordinates(rgba: [Float], weights: [Float]) -> SIMD2<Float>? {
        let n = min(rgba.count / 4, weights.count)
        var sum = SIMD3<Float>(0, 0, 0)
        var wsum: Float = 0
        for i in 0..<n where weights[i] > 0 {
            let p = SIMD3<Float>(rgba[4 * i], rgba[4 * i + 1], rgba[4 * i + 2])
            guard p.min() > 0 else { continue }
            sum += weights[i] * (p / p.y)
            wsum += weights[i]
        }
        guard wsum > 0, sum.x > 0, sum.z > 0 else { return nil }
        let m = sum / wsum
        return SIMD2<Float>(log2f(m.x / m.z), 0.5 * log2f(m.x * m.z))
    }

    static let identity = SIMD3<Float>(1, 1, 1)

    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素（小图即可）
    ///   - whiteLevel: 传感器（或视频）白点
    ///   - strength: 0 = 不校正（完全用拍摄时白平衡），1 = 校正到中性
    ///   - sceneKelvin: 系统自动白平衡测得的光源色温（取景：设备当前白平衡；成片：DNG 的拍摄时色温）；
    ///     不知道时（nil）两个方向都只做很少的校正
    static func compute(rgba: [Float], whiteLevel: Float, strength: Float, sceneKelvin: Float?) -> SIMD3<Float> {
        estimate(rgba: rgba, whiteLevel: whiteLevel, strength: strength, sceneKelvin: sceneKelvin).gains
    }

    /// 色温方向允许的最大校正（log2，按 R/B 的一半计）：(变冷/去偏黄, 变暖/去偏蓝)
    static func temperatureLimits(sceneKelvin: Float?) -> (cool: Float, warm: Float) {
        guard let k = sceneKelvin, k.isFinite, k > 1000 else { return (0.15, 0) }
        let cool = 0.6 * (1 - ColorMath.smoothstep(3300, 4000, k))
        return (cool, 0)
    }

    static func estimate(rgba: [Float], whiteLevel: Float, strength: Float, sceneKelvin: Float?) -> Estimate {
        let none = Estimate(gains: identity, confidence: 0)
        let n = rgba.count / 4
        guard n >= 64, strength > 0.001 else { return none }

        let lumaW = ColorMath.lumaP3
        var pixels: [SIMD3<Float>] = []
        var weights: [Float] = []
        var index: [Int] = []
        pixels.reserveCapacity(n)
        weights.reserveCapacity(n)
        index.reserveCapacity(n)
        let clip = whiteLevel * 0.95
        let dark = whiteLevel * 0.004
        for i in 0..<n {
            let p = SIMD3<Float>(rgba[4 * i], rgba[4 * i + 1], rgba[4 * i + 2])
            guard p.min() > 0, p.max() < clip else { continue }   // 过曝（某个通道到顶）的像素颜色不可信
            let y = simd_dot(p, lumaW)
            guard y > dark else { continue }
            pixels.append(p)
            weights.append(sqrtf(y / whiteLevel))   // 亮的像素噪声小，更可信
            index.append(i)
        }
        guard pixels.count >= 64 else { return none }
        let totalWeight = weights.reduce(0, +)

        // 迭代找灰：估计光源颜色 e（以绿色为 1），每一轮以上一轮的结果为中心、范围逐步收窄
        var e = SIMD3<Float>(1, 1, 1)
        var coverage: Float = 0
        var warmWeight: Float = 0
        var coolWeight: Float = 0
        var finalWeights = [Float](repeating: 0, count: n)
        let sigmas: [Float] = [0.22, 0.15, 0.10]
        for (round, sigma) in sigmas.enumerated() {
            let inv2s2 = 1 / (2 * sigma * sigma)
            let last = round == sigmas.count - 1
            var sum = SIMD3<Float>(0, 0, 0)
            var wsum: Float = 0
            for (k, p) in pixels.enumerated() {
                let q = p / e
                let rg = logf(q.x / q.y)
                let bg = logf(q.z / q.y)
                let w = weights[k] * expf(-(rg * rg + bg * bg) * inv2s2)
                if w < 1e-6 { continue }
                // 第一轮还能同时看到冷暖两组近灰区域。后续迭代可能只剩占比大的那组。
                if round == 0 {
                    let distance = rg * rg + bg * bg
                    let neutral = 1 - ColorMath.smoothstep(0.025, 0.06, distance)
                    let evidence = w * neutral * ColorMath.smoothstep(0.08, 0.18, abs(rg - bg))
                    if rg > bg { warmWeight += evidence } else { coolWeight += evidence }
                }
                sum += w * (p / max(p.y, 1e-6))
                wsum += w
                if last { finalWeights[index[k]] = w }
            }
            guard wsum > 0 else { return none }
            let est = sum / wsum
            e = SIMD3<Float>(est.x / est.y, 1, est.z / est.y)
            coverage = wsum / max(totalWeight, 1e-6)
        }

        // 可信度：灰色占比 2% 以下完全不校正，10% 以上完全可信，中间平滑过渡
        // 两种色偏同时占据画面时，降低整幅去偏色力度，保留局部光源的颜色。
        let minority = min(warmWeight, coolWeight) / max(totalWeight, 1e-6)
        let mixed = ColorMath.smoothstep(0.06, 0.20, minority)
        let confidence = ColorMath.smoothstep(0.02, 0.10, coverage) * (1 - 0.75 * mixed)
        guard confidence > 0.001 else { return none }

        // 需要的校正（log2）：把光源 e 拉回中性
        let cr = -log2f(e.x)
        let cb = -log2f(e.z)
        // 分解：色温方向（红升蓝降 = 变暖）与色调方向（红蓝同升 = 偏品红）
        let k = strength * confidence
        // 色温方向（正 = 变暖 / 去偏蓝，负 = 变冷 / 去偏黄），按光源色温限幅（见上方说明）
        let limits = temperatureLimits(sceneKelvin: sceneKelvin)
        let temp = min(max((cr - cb) * 0.5, -limits.cool), limits.warm) * k
        let tint = min(max((cr + cb) * 0.5, -0.15), 0.15) * k * 0.6
        var g = SIMD3<Float>(exp2f(temp + tint), 1, exp2f(-temp + tint))
        g /= simd_dot(g, lumaW)          // 保持亮度
        return Estimate(gains: g, confidence: confidence,
                        deltaTemperature: 2 * temp, deltaTint: tint, weights: finalWeights)
    }
}
