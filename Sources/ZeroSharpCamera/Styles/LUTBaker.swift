import Foundation

/// 已经“烘焙”好、可直接交给 CIColorCube 的 LUT 数据（RGBA 32 位浮点，原文件尺寸）。
final class BakedLUT {
    let key: String
    let dimension: Int
    let data: Data
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>

    init(key: String, dimension: Int, data: Data, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>) {
        self.key = key
        self.dimension = dimension
        self.data = data
        self.domainMin = domainMin
        self.domainMax = domainMax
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
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        return BakedLUT(key: key, dimension: n, data: data, domainMin: lut.domainMin, domainMax: lut.domainMax)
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
