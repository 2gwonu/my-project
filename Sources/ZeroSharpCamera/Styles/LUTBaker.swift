import Foundation

/// 已经“烘焙”好、可直接交给 CIColorCube 的 LUT 数据（RGBA 32 位浮点，原文件尺寸）。
final class BakedLUT {
    let key: String
    let dimension: Int
    let data: Data
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// 亮度统一：色调曲线应当把场景中灰放到的显示亮度（线性），让套完这个 LUT 后中灰仍在约 0.18。
    /// 不套 LUT 时是 0.18。见 LUTBaker.neutralMidOut。
    let midOut: Float

    init(key: String, dimension: Int, data: Data, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>,
         midOut: Float = 0.18) {
        self.key = key
        self.dimension = dimension
        self.data = data
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.midOut = midOut
    }

    var hasCustomDomain: Bool {
        domainMin != SIMD3<Float>(repeating: 0) || domainMax != SIMD3<Float>(repeating: 1)
    }
}

/// 把“风格强度 / 肤色保护 / 中性灰保护”直接烘焙进 LUT 的每个格点：
/// - 只需一次 CIColorCube 采样，没有额外的混合 pass；
/// - 强度混合在 sRGB 编码空间进行（与 LUT 本身的空间一致），对三线性插值来说是精确的；
/// - 保护权重都是输入颜色的平滑函数，所以烘焙后的 LUT 依然平滑，不会出现色块。
enum LUTBaker {
    static func bake(_ lut: CubeLUT, key: String, strength: Float,
                     skinProtect: Float, neutralProtect: Float, allowProtection: Bool) -> BakedLUT {
        let n = lut.size
        let count = n * n * n
        let s = ColorMath.clamp01(strength)
        let skin = allowProtection ? ColorMath.clamp01(skinProtect) : 0
        let neutral = allowProtection ? ColorMath.clamp01(neutralProtect) : 0
        let dmin = lut.domainMin
        let span = lut.domainMax - lut.domainMin
        let inv = 1 / Float(n - 1)

        var out = [Float](repeating: 1, count: count * 4)
        lut.values.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                for b in 0..<n {
                    for g in 0..<n {
                        for r in 0..<n {
                            let idx = r + n * (g + n * b)
                            let input = SIMD3<Float>(dmin.x + span.x * Float(r) * inv,
                                                     dmin.y + span.y * Float(g) * inv,
                                                     dmin.z + span.z * Float(b) * inv)
                            let l = SIMD3<Float>(src[3 * idx], src[3 * idx + 1], src[3 * idx + 2])
                            var o = input + (l - input) * s
                            if skin > 0 || neutral > 0 {
                                o = protect(input: input, output: o, skin: skin, neutral: neutral)
                            }
                            dst[4 * idx] = o.x
                            dst[4 * idx + 1] = o.y
                            dst[4 * idx + 2] = o.z
                            dst[4 * idx + 3] = 1
                        }
                    }
                }
            }
        }
        let mid = neutralMidOut(out, n: n, domainMin: dmin, span: span)
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return BakedLUT(key: key, dimension: n, data: data, domainMin: lut.domainMin, domainMax: lut.domainMax,
                        midOut: mid)
    }

    // MARK: - 亮度统一

    /// 保留 LUT 自身亮度偏移的比例。0 = 完全统一到中灰，1 = 不处理。
    /// 内置胶片 LUT 实测会让中间调亮 0.8 档（Portra 400）到暗 0.3 档（Acros）不等，
    /// 换风格时照片忽亮忽暗、自动亮度白算了。专业调色的做法是“风格只改颜色和反差，不改曝光”；
    /// 这里保留 1/4，留一点“Portra 通透、Velvia 浓重”的味道。
    static let keepBrightnessShift: Float = 0.25

    /// 找出“送进 LUT 的灰色要多亮，LUT 输出的中灰才正好是 0.18（显示线性）”，
    /// 再把色调曲线的中灰输出设到那里。曲线白点不变（白还是白），所以高光、暗部的风格特征都保留，
    /// 只是整体亮度和「原片」一致。和先压暗再套 LUT 不同，不会让高光发灰。
    static func neutralMidOut(_ baked: [Float], n: Int, domainMin: SIMD3<Float>, span: SIMD3<Float>) -> Float {
        func outY(_ x: Float) -> Float {
            let e = ColorMath.linearToSRGB(x)
            let o = sample(baked, n: n, at: (SIMD3<Float>(repeating: e) - domainMin) / span)
            let l = SIMD3<Float>(ColorMath.srgbToLinear(max(o.x, 0)),
                                 ColorMath.srgbToLinear(max(o.y, 0)),
                                 ColorMath.srgbToLinear(max(o.z, 0)))
            return ColorMath.dot3(l, ColorMath.luma709)
        }
        var lo: Float = 0.03, hi: Float = 0.60
        // 输出不单调或范围异常的 LUT：不处理
        guard outY(lo) < 0.18, outY(hi) > 0.18 else { return 0.18 }
        for _ in 0..<32 {
            let m = 0.5 * (lo + hi)
            if outY(m) < 0.18 { lo = m } else { hi = m }
        }
        let x = 0.5 * (lo + hi)
        let kept = 0.18 * powf(x / 0.18, 1 - keepBrightnessShift)
        return min(max(kept, 0.09), 0.30)     // 最多修正 ±1 档
    }

    /// 在烘焙好的 RGBA 数据上做三线性采样（坐标 0…1，红色变化最快）
    private static func sample(_ d: [Float], n: Int, at p: SIMD3<Float>) -> SIMD3<Float> {
        let f = SIMD3<Float>(min(max(p.x, 0), 1), min(max(p.y, 0), 1), min(max(p.z, 0), 1)) * Float(n - 1)
        let i0 = SIMD3<Int>(min(Int(f.x), n - 2), min(Int(f.y), n - 2), min(Int(f.z), n - 2))
        let t = f - SIMD3<Float>(Float(i0.x), Float(i0.y), Float(i0.z))
        var acc = SIMD3<Float>(repeating: 0)
        for db in 0...1 {
            for dg in 0...1 {
                for dr in 0...1 {
                    let w = (dr == 1 ? t.x : 1 - t.x) * (dg == 1 ? t.y : 1 - t.y) * (db == 1 ? t.z : 1 - t.z)
                    let idx = 4 * ((i0.x + dr) + n * ((i0.y + dg) + n * (i0.z + db)))
                    acc += w * SIMD3<Float>(d[idx], d[idx + 1], d[idx + 2])
                }
            }
        }
        return acc
    }

    /// 保护：保留 LUT 带来的明暗变化，但把颜色（色相 + 饱和度）拉回到原始输入。
    static func protect(input i: SIMD3<Float>, output o: SIMD3<Float>, skin: Float, neutral: Float) -> SIMD3<Float> {
        let w = ColorMath.luma709
        let yi = ColorMath.dot3(i, w)
        let yo = ColorMath.dot3(o, w)
        let mx = max(i.x, max(i.y, i.z))
        let mn = min(i.x, min(i.y, i.z))
        let chroma = mx - mn
        let target = i - SIMD3<Float>(repeating: yi) + SIMD3<Float>(repeating: yo)
        var result = o

        // 中性灰保护：输入越接近中性灰，越保持中性（高斯衰减）
        if neutral > 0 {
            let q = chroma / 0.07
            let wN = neutral * expf(-q * q)
            result = ColorMath.mix3(result, target, wN)
        }

        // 肤色保护：色相约 24°（橙色）、中等饱和、中等亮度的区域
        if skin > 0 && chroma > 1e-4 {
            var hue: Float
            if mx == i.x {
                hue = 60 * fmodf((i.y - i.z) / chroma, 6)
            } else if mx == i.y {
                hue = 60 * ((i.z - i.x) / chroma + 2)
            } else {
                hue = 60 * ((i.x - i.y) / chroma + 4)
            }
            if hue < 0 { hue += 360 }
            var dh = abs(hue - 24)
            if dh > 180 { dh = 360 - dh }
            let qh = dh / 13
            let wHue = expf(-qh * qh)
            let sat = chroma / max(mx, 1e-4)
            let wSat = ColorMath.smoothstep(0.06, 0.16, sat) * (1 - ColorMath.smoothstep(0.55, 0.80, sat))
            let wLum = ColorMath.smoothstep(0.10, 0.25, yi) * (1 - ColorMath.smoothstep(0.92, 0.99, yi))
            let wS = skin * wHue * wSat * wLum
            result = ColorMath.mix3(result, target, wS)
        }
        return result
    }
}

/// 线程安全的 LUT 缓存：解析结果 + 烘焙结果
final class LUTStore {
    static let shared = LUTStore()

    private let lock = NSLock()
    private var luts: [String: CubeLUT] = [:]
    private var baked: [String: BakedLUT] = [:]
    private var bakedOrder: [String] = []

    func set(_ lut: CubeLUT, for id: String) {
        lock.lock(); defer { lock.unlock() }
        luts[id] = lut
    }

    func remove(id: String) {
        lock.lock(); defer { lock.unlock() }
        luts[id] = nil
        let prefix = id + "|"
        baked = baked.filter { !$0.key.hasPrefix(prefix) }
        bakedOrder.removeAll { $0.hasPrefix(prefix) }
    }

    func lut(for id: String) -> CubeLUT? {
        lock.lock(); defer { lock.unlock() }
        return luts[id]
    }

    func baked(for style: FilmStyle, adjustments a: StyleAdjustments) -> BakedLUT? {
        guard style.usesLUT, let lut = lut(for: style.id) else { return nil }
        func q(_ v: Float) -> Int { Int((v * 100).rounded()) }
        let allow = style.allowsProtection
        let key = "\(style.id)|\(q(a.strength))|\(allow ? q(a.skinProtect) : 0)|\(allow ? q(a.neutralProtect) : 0)"

        lock.lock()
        if let hit = baked[key] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let result = LUTBaker.bake(lut, key: key,
                                   strength: Float(q(a.strength)) / 100,
                                   skinProtect: Float(q(a.skinProtect)) / 100,
                                   neutralProtect: Float(q(a.neutralProtect)) / 100,
                                   allowProtection: allow)
        lock.lock()
        baked[key] = result
        bakedOrder.append(key)
        while bakedOrder.count > 40 {
            let old = bakedOrder.removeFirst()
            baked[old] = nil
        }
        lock.unlock()
        return result
    }
}
