import Foundation
import simd

/// 已经“烘焙”好、可直接交给 CIColorCube 的 LUT 数据（RGBA 32 位浮点，原文件尺寸）。
final class BakedLUT {
    let key: String
    let dimension: Int
    let data: Data
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    /// 非空：原生版 LUT，输入是“相对中灰的档数”对数编码（lo…hi 档 → 0…1），输出是 sRGB 编码。
    /// 这种 LUT 自带影调曲线，处理链会跳过 zsTone，改用 zsLogEncode 直接喂场景线性数据。
    let logDomain: SIMD2<Float>?
    /// 原生版的曝光校准（EV，≤ 0）：很多负片 LUT 是用“多曝一档”的底片扫描做的，中灰被提亮 0.5–0.8 档，
    /// 套上后整张照片偏亮。真的胶片相机按标称感光度曝光、中灰印出来就是中灰，
    /// 所以把这部分提亮的一半用曝光扣回来（只改曝光，不改滤镜的颜色和影调形状；另一半保留，作为这款胶片的个性）。
    let exposureTrim: Float

    init(key: String, dimension: Int, data: Data, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>,
         logDomain: SIMD2<Float>? = nil, exposureTrim: Float = 0) {
        self.key = key
        self.dimension = dimension
        self.data = data
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.logDomain = logDomain
        self.exposureTrim = exposureTrim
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
    /// 内置 6s / 7 风格。以实测 LUT 为底，恢复单帧直出的深阴影和明亮的浅色调。
    /// 只在烘焙时调整，三个通道共用权重，避免单独截断引起色偏。
    static func earlyPhone(input: SIMD3<Float>, fitted: SIMD3<Float>) -> SIMD3<Float> {
        let y = ColorMath.dot3(input, ColorMath.luma709)
        let toe = 1 - ColorMath.smoothstep(0.04, 0.17, y)
        let shoulder = ColorMath.smoothstep(0.80, 0.98, y)
        let base = ColorMath.mix3(fitted, input, 0.12 * toe + 0.32 * shoulder)

        // 避开黑白端点与中灰，让背光处沉下去，日照处更快走向白色。
        let shadow = ColorMath.smoothstep(0.075, 0.22, y) * (1 - ColorMath.smoothstep(0.22, 0.46, y))
        let sunlight = ColorMath.smoothstep(0.5, 0.76, y) * (1 - ColorMath.smoothstep(0.76, 0.98, y))
        let darkened = base * (1 - 0.075 * shadow)
        let toned = ColorMath.mix3(darkened, SIMD3<Float>(repeating: 1), 0.060 * sunlight)

        // 暖光下保留一点红黄倾向；蓝天和接近白点的区域不额外染黄。
        let warm = ColorMath.smoothstep(0.015, 0.19, input.x - input.z)
            * ColorMath.smoothstep(0.12, 0.45, y) * (1 - ColorMath.smoothstep(0.72, 0.92, y))
        return SIMD3(toned.x + (1 - toned.x) * (0.032 * warm), toned.y, toned.z * (1 - 0.025 * warm))
    }

    static func bake(_ lut: CubeLUT, key: String, strength: Float,
                     skinProtect: Float, neutralProtect: Float, allowProtection: Bool, earlyPhone: Bool = false) -> BakedLUT {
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
                            let mapped = earlyPhone ? Self.earlyPhone(input: input, fitted: l) : l
                            var o = input + (mapped - input) * s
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

    // MARK: - 原生版

    /// 烘焙原生版 LUT（说明见 NativeFilm）。输入：线性 Display P3 场景数据按档数对数编码；输出：sRGB 编码。
    ///
    /// 每个格点：
    /// 1. 还原场景线性颜色，算亮度 Y（相对中灰的档数 s）；
    /// 2. 胶片影调 T(s)：s ≤ +0.5 与普通版完全一致（数码曲线 → 原 LUT 灰阶 → 亮度），
    ///    之上接一段 C1 连续的肩部 e = 1 − (1−e₀)·exp(−(αt + βt²))（sRGB 编码值），latitude 档内到 98.5%；
    /// 3. 颜色按比例保持，高光按 pathToWhite 去饱和，再平滑收进 sRGB 色域；
    /// 4. 套原 LUT 取颜色：先用原 LUT 灰轴反查出“它会映射到目标亮度的输入”，在那里取色，再把亮度换成 T 的结果
    ///    （中间调与直接套 LUT 完全一致，色卡验证 ΔE < 1；影调只由 T 决定）；
    /// 5. 风格强度：与“不套 LUT 的数码曲线版本”在 sRGB 编码空间混合，0 = 原片观感；再做肤色 / 中性灰保护。
    static func bakeNative(_ lut: CubeLUT, key: String, film: NativeFilm, strength: Float,
                           skinProtect: Float, neutralProtect: Float, allowProtection: Bool) -> BakedLUT {
        let n = 48
        let lo = NativeFilm.logLo
        let hi = NativeFilm.logHi
        let span = hi - lo
        let s = ColorMath.clamp01(strength)
        let skin = allowProtection ? ColorMath.clamp01(skinProtect) : 0
        let neutral = allowProtection ? ColorMath.clamp01(neutralProtect) : 0
        let src = LUTSampler(lut)
        let ref = ToneCurve(contrast: ToneCurve.baseContrast, white: 0.18 * 8)

        // 原 LUT 灰轴：编码灰度 g → 输出亮度（线性）
        let greyCount = 1024
        let greyY: [Float] = (0..<greyCount).map { i in
            let g = Float(i) / Float(greyCount - 1)
            return ColorMath.dot3(ColorMath.srgbToLinear3(src.sample(SIMD3<Float>(repeating: g))), ColorMath.luma709)
        }
        func lutGrey(_ g: Float) -> Float {
            let x = ColorMath.clamp01(g) * Float(greyCount - 1)
            let i = min(Int(x), greyCount - 2)
            let f = x - Float(i)
            return greyY[i] + (greyY[i + 1] - greyY[i]) * f
        }
        // 反查：显示亮度 → 原 LUT 需要的编码灰度（灰轴先做单调化，保证可逆）
        let greyMono: [Float] = {
            var m = greyY
            for i in 1..<greyCount { m[i] = max(m[i], m[i - 1] + 1e-7) }
            return m
        }()
        func lutGreyInverse(_ y: Float) -> Float {
            if y <= greyMono[0] { return 0 }
            if y >= greyMono[greyCount - 1] { return 1 }
            var lo = 0, hi = greyCount - 1
            while hi - lo > 1 {
                let mid = (lo + hi) / 2
                if greyMono[mid] <= y { lo = mid } else { hi = mid }
            }
            let f = (y - greyMono[lo]) / max(greyMono[hi] - greyMono[lo], 1e-9)
            return (Float(lo) + f) / Float(greyCount - 1)
        }
        // 普通版在中灰附近的影调（数码曲线 → 原 LUT 灰轴）
        func original(_ stops: Float) -> Float {
            lutGrey(ColorMath.linearToSRGB(ref.display(0.18 * exp2f(stops))))
        }

        // 肩部参数
        let sk: Float = 0.5
        let h: Float = 0.01
        let ek = min(ColorMath.linearToSRGB(original(sk)), 0.97)
        let mk = max((ColorMath.linearToSRGB(original(sk + h)) - ColorMath.linearToSRGB(original(sk - h))) / (2 * h), 0.02)
        let L = max(film.latitude, 0.5)
        let alpha = mk / (1 - ek)
        let target = logf((1 - ek) / 0.015)
        // 保证整个范围单调
        let beta = max((target - alpha * L) / (L * L), -alpha / (2 * max(L + 3, hi - sk + 0.5)))

        // 影调表：档数 → 显示线性亮度（胶片版、普通版各一张）
        let tCount = 2048
        let tFilm: [Float] = (0..<tCount).map { i in
            let st = lo + span * Float(i) / Float(tCount - 1)
            if st <= sk { return original(st) }
            let t = st - sk
            let e = 1 - (1 - ek) * expf(-(alpha * t + beta * t * t))
            return ColorMath.srgbToLinear(min(e, 0.998))
        }
        let tRef: [Float] = (0..<tCount).map { i in
            ref.display(0.18 * exp2f(lo + span * Float(i) / Float(tCount - 1)))
        }
        func table(_ tab: [Float], _ st: Float) -> Float {
            let x = min(max((st - lo) / span, 0), 1) * Float(tCount - 1)
            let i = min(Int(x), tCount - 2)
            let f = x - Float(i)
            return tab[i] + (tab[i + 1] - tab[i]) * f
        }

        // 场景线性（P3）+ 目标亮度 → sRGB 编码（颜色按比例、高光去饱和、平滑收进色域）
        func render(_ rgb: SIMD3<Float>, Y: Float, Yo: Float, pathToWhite: Float) -> SIMD3<Float> {
            var d = rgb * (Yo / Y) - SIMD3<Float>(repeating: Yo)
            d *= 1 - pathToWhite * ColorMath.smoothstep(0.55, 1.0, Yo)
            let p3 = SIMD3<Float>(repeating: Yo) + d
            let lin = ColorMath.p3ToSRGB(p3)
            let Ys = ColorMath.dot3(lin, ColorMath.luma709)
            if Ys >= 1 { return SIMD3<Float>(repeating: 1) }
            if Ys <= 0 { return SIMD3<Float>(repeating: 0) }
            let c = ColorMath.compressChroma(Y: Ys, d: lin - SIMD3<Float>(repeating: Ys), knee: 0.85)
            return ColorMath.linearToSRGB3(simd_clamp(c, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1)))
        }

        let yShoulder = original(sk)
        let yLutTop = 0.97 * greyMono[greyCount - 1]

        let inv = 1 / Float(n - 1)
        var out = [Float](repeating: 1, count: n * n * n * 4)
        out.withUnsafeMutableBufferPointer { dst in
            // 每个 b 平面写入互不重叠的区域，可以多核并行（48³ 一次约十几毫秒）
            DispatchQueue.concurrentPerform(iterations: n) { b in
                for g in 0..<n {
                    for r in 0..<n {
                        let idx = r + n * (g + n * b)
                        let v = SIMD3<Float>(Float(r), Float(g), Float(b)) * inv
                        let rgb = SIMD3<Float>(0.18 * exp2f(lo + span * v.x),
                                               0.18 * exp2f(lo + span * v.y),
                                               0.18 * exp2f(lo + span * v.z))
                        let Y = max(ColorMath.dot3(rgb, ColorMath.lumaP3), 1e-9)
                        let st = log2f(Y / 0.18)

                        // 普通（不套 LUT）的版本：强度 0 的终点
                        let base = render(rgb, Y: Y, Yo: table(tRef, st), pathToWhite: 0.35)

                        // 胶片版：目标亮度 Yo 由 T 决定；喂给原 LUT 的是“LUT 设计时会被映射到 Yo 的那个输入亮度”，
                        // 这样 LUT 取色的位置和它本来的用法一致（中间调与直接套 LUT 相同），再把亮度换成 Yo。
                        // 如果直接喂已经提亮过的画面，负片 LUT 会在偏亮区域取色，颜色被多收一遍、发灰。
                        // 高光里（胶片肩部起点 → 原 LUT 白点的 97%）平滑过渡回“直接按 Yo 取色”：
                        // 有些 LUT 的灰阶最高只到 0.95 左右，反查在那附近会撞到上限，颜色会突然塌掉。
                        let Yo = table(tFilm, st)
                        let wHi = ColorMath.smoothstep(yShoulder, max(yLutTop, yShoulder + 0.05), Yo)
                        let yIn = ColorMath.srgbToLinear(lutGreyInverse(Yo)) * (1 - wHi) + Yo * wHi
                        let x = render(rgb, Y: Y, Yo: max(yIn, 1e-9), pathToWhite: film.pathToWhite)
                        let yx = ColorMath.dot3(ColorMath.srgbToLinear3(x), ColorMath.luma709)
                        let yf = lutGrey(ColorMath.linearToSRGB(yx))
                        var col = ColorMath.srgbToLinear3(src.sample(x)) * (Yo / max(yf, 1e-6))
                        col = simd_clamp(col, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1.2))
                        let filmOut = ColorMath.linearToSRGB3(col)

                        var o = base + (filmOut - base) * s
                        if skin > 0 || neutral > 0 {
                            o = protect(input: base, output: o, skin: skin, neutral: neutral)
                        }
                        dst[4 * idx] = o.x
                        dst[4 * idx + 1] = o.y
                        dst[4 * idx + 2] = o.z
                        dst[4 * idx + 3] = 1
                    }
                }
            }
        }
        let data = out.withUnsafeBufferPointer { Data(buffer: $0) }
        // 曝光校准：这款 LUT 把 18% 中灰提亮了多少档（按强度折算），扣回一半
        let lift = log2f(max(original(0), 1e-4) / max(ref.display(0.18), 1e-4))
        let trim = -0.5 * max(lift, 0) * s
        return BakedLUT(key: key, dimension: n, data: data,
                        domainMin: SIMD3<Float>(repeating: 0), domainMax: SIMD3<Float>(repeating: 1),
                        logDomain: SIMD2<Float>(lo, hi), exposureTrim: trim.isFinite ? trim : 0)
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

/// 对 .cube 数据做三线性采样（输入是 LUT 自己的定义域）
struct LUTSampler {
    let n: Int
    let values: [Float]
    let dmin: SIMD3<Float>
    let invSpan: SIMD3<Float>

    init(_ lut: CubeLUT) {
        n = lut.size
        values = lut.values
        dmin = lut.domainMin
        invSpan = 1 / (lut.domainMax - lut.domainMin)
    }

    func sample(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let m = Float(n - 1)
        let p = simd_clamp((c - dmin) * invSpan, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1)) * m
        let i0 = SIMD3<Int>(min(Int(p.x), n - 2), min(Int(p.y), n - 2), min(Int(p.z), n - 2))
        let f = p - SIMD3<Float>(Float(i0.x), Float(i0.y), Float(i0.z))
        func at(_ r: Int, _ g: Int, _ b: Int) -> SIMD3<Float> {
            let k = 3 * (r + n * (g + n * b))
            return SIMD3<Float>(values[k], values[k + 1], values[k + 2])
        }
        let c00 = at(i0.x, i0.y, i0.z) + (at(i0.x + 1, i0.y, i0.z) - at(i0.x, i0.y, i0.z)) * f.x
        let c10 = at(i0.x, i0.y + 1, i0.z) + (at(i0.x + 1, i0.y + 1, i0.z) - at(i0.x, i0.y + 1, i0.z)) * f.x
        let c01 = at(i0.x, i0.y, i0.z + 1) + (at(i0.x + 1, i0.y, i0.z + 1) - at(i0.x, i0.y, i0.z + 1)) * f.x
        let c11 = at(i0.x, i0.y + 1, i0.z + 1) + (at(i0.x + 1, i0.y + 1, i0.z + 1) - at(i0.x, i0.y + 1, i0.z + 1)) * f.x
        let c0 = c00 + (c10 - c00) * f.y
        let c1 = c01 + (c11 - c01) * f.y
        return c0 + (c1 - c0) * f.z
    }
}

/// 线程安全的 LUT 缓存：解析结果 + 烘焙结果
final class LUTStore {
    static let shared = LUTStore()

    private let lock = NSLock()
    private var luts: [String: CubeLUT] = [:]
    private var baked: [String: BakedLUT] = [:]
    private var bakedOrder: [String] = []
    // 64³ 的 RGBA Float 表每份 4 MiB；拖动强度时不能只按份数限制。
    private let byteBudget = 96 * 1024 * 1024
    private var bakedBytes = 0

    func set(_ lut: CubeLUT, for id: String) {
        lock.lock(); defer { lock.unlock() }
        luts[id] = lut
    }

    func remove(id: String) {
        lock.lock(); defer { lock.unlock() }
        luts[id] = nil
        let prefix = id + "|"
        for key in bakedOrder where key.hasPrefix(prefix) {
            bakedBytes -= baked.removeValue(forKey: key)?.data.count ?? 0
        }
        bakedOrder.removeAll { $0.hasPrefix(prefix) }
    }

    func lut(for id: String) -> CubeLUT? {
        lock.lock(); defer { lock.unlock() }
        return luts[id]
    }

    /// - Parameter useNative: 设置里的“原生算法”。风格本身有原生参数时才生效。
    func baked(for style: FilmStyle, adjustments a: StyleAdjustments, useNative: Bool) -> BakedLUT? {
        guard style.usesLUT, let lut = lut(for: style.id) else { return nil }
        func q(_ v: Float) -> Int { Int((v * 100).rounded()) }
        let allow = style.allowsProtection
        let native = useNative ? style.native : nil
        let earlyPhone: Bool
        if case .bundled(let url) = style.source, style.category == .digital {
            earlyPhone = url.deletingPathExtension().lastPathComponent.lowercased() == "early iphone"
        } else {
            earlyPhone = false
        }
        let key = "\(style.id)|\(q(a.strength))|\(allow ? q(a.skinProtect) : 0)|\(allow ? q(a.neutralProtect) : 0)"
            + (native == nil ? "" : "|native") + (earlyPhone ? "|earlyPhone" : "")

        lock.lock()
        if let hit = baked[key] {
            if bakedOrder.last != key {
                bakedOrder.removeAll { $0 == key }
                bakedOrder.append(key)
            }
            lock.unlock()
            return hit
        }
        lock.unlock()

        let result: BakedLUT
        if let film = native {
            result = LUTBaker.bakeNative(lut, key: key, film: film,
                                         strength: Float(q(a.strength)) / 100,
                                         skinProtect: Float(q(a.skinProtect)) / 100,
                                         neutralProtect: Float(q(a.neutralProtect)) / 100,
                                         allowProtection: allow)
        } else {
            result = LUTBaker.bake(lut, key: key,
                                   strength: Float(q(a.strength)) / 100,
                                   skinProtect: Float(q(a.skinProtect)) / 100,
                                   neutralProtect: Float(q(a.neutralProtect)) / 100,
                                   allowProtection: allow, earlyPhone: earlyPhone)
        }
        lock.lock()
        defer { lock.unlock() }
        // 预热和取景可能同时烘焙同一份，不能重复记账或把已删除的 LUT 放回缓存。
        if let hit = baked[key] { return hit }
        guard luts[style.id] != nil else { return nil }
        baked[key] = result
        bakedBytes += result.data.count
        bakedOrder.append(key)
        while bakedOrder.count > 60 || bakedBytes > byteBudget {
            let old = bakedOrder.removeFirst()
            bakedBytes -= baked.removeValue(forKey: old)?.data.count ?? 0
        }
        return result
    }
}
