import Foundation

/// 取景框自动校准曲线。
///
/// 每拍一张照片，比较“按下快门那一刻的取景帧”与“最终成片”（都在套完 LUT、加颗粒之前取样）的
/// 亮度直方图和平均色彩，求出一条单调、平滑的校正曲线 + 三通道增益，与历史结果加权平均后保存。
/// 之后的取景画面都会套用这条曲线，越拍越接近成片。每颗镜头分开校准。
struct CalibrationCurve: Codable, Equatable {
    /// 33 个采样点，x = i / 32（sRGB 编码亮度）
    var curve: [Float]
    /// 三通道增益（旧版的整体偏色校正）。有了按颜色校准以后不再更新，整体偏色由按颜色校准里的偏色项接管
    var gains: [Float]
    var count: Int
    /// 按颜色校准的参数（见 PreviewColorModel）；nil = 还没学过（旧数据）
    var hue: [Float]? = nil
    /// 按颜色校准累加的最小二乘方程（每拍一张旧数据乘 0.97）
    var normalA: [Double]? = nil
    var normalB: [Double]? = nil
    /// 亮度曲线的套法：1 = 红绿蓝三个通道分别过曲线，0 = 只调亮度、三个通道按同一比例缩放（颜色比例不变），中间 = 两者混合。
    /// nil = 还没学过，按 0.5。每颗镜头从照片里学（见 fitAlpha）
    var alpha: Float? = nil
    /// 学 alpha 用的累加量（每拍一张旧数据乘 0.97）
    var alphaNum: Double? = nil
    var alphaDen: Double? = nil

    var hasColorModel: Bool { hue?.count == PreviewColorModel.paramCount }

    static let identity = CalibrationCurve(curve: (0...32).map { Float($0) / 32 }, gains: [1, 1, 1], count: 0)

    var isIdentity: Bool { count == 0 }

    func value(at x: Float) -> Float {
        let t = min(max(x, 0), 1) * 32
        let i = min(Int(t), 31)
        let f = t - Float(i)
        return curve[i] + (curve[i + 1] - curve[i]) * f
    }

    /// 亮度曲线 + 三通道增益。
    ///
    /// 为什么有两种套法：这条曲线是按“亮度”学的（取景和成片的亮度直方图对齐），
    /// 但取景和成片的亮度差别可能来自两种处理：苹果视频流把红绿蓝三个通道分别过一条曲线（这时颜色浓淡也跟着变，
    /// 应该同样分通道套回去），或者只调亮度（这时分通道套会在曲线陡的地方把颜色拉浓、拉偏——
    /// 实测：亮部皮肤取景比成片浓一倍多、偏红）。哪种是对的要看手机，所以每颗镜头从照片里学 alpha
    /// （模拟：两种视频流各自都能选对，亮部皮肤色差 3.6 → 0.2）。
    func toneMapped(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let a = alpha ?? 0.5
        if a >= 0.999 { return perChannel(v) }
        if a <= 0.001 { return lumaOnly(v) }
        return perChannel(v) * a + lumaOnly(v) * (1 - a)
    }

    /// 红绿蓝三个通道分别过曲线再乘增益（和 CIColorCurves 的做法一样）
    func perChannel(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(ColorMath.clamp01(value(at: v.x) * gains[0]),
                     ColorMath.clamp01(value(at: v.y) * gains[1]),
                     ColorMath.clamp01(value(at: v.z) * gains[2]))
    }

    /// 只调亮度：亮度（sRGB 编码值的 Rec.709 加权，和直方图同一种）过曲线，三个通道按同一比例缩放；
    /// 缩放后超过 1 的，保持亮度往白色收（不会因为截断变色）
    func lumaOnly(_ v: SIMD3<Float>) -> SIMD3<Float> {
        let y = 0.2126 * v.x + 0.7152 * v.y + 0.0722 * v.z
        let y2 = value(at: y)
        var o = v * (y2 / max(y, 1e-4))
        let mx = max(o.x, o.y, o.z)
        if mx > 1 {
            let k = (1 - y2) / max(mx - y2, 1e-6)
            o = SIMD3<Float>(repeating: y2) + (o - SIMD3<Float>(repeating: y2)) * k
        }
        o = o * SIMD3<Float>(gains[0], gains[1], gains[2])
        return SIMD3<Float>(ColorMath.clamp01(o.x), ColorMath.clamp01(o.y), ColorMath.clamp01(o.z))
    }

    /// 用一张照片的格子学 alpha：两种套法的结果线性混合，最小二乘求最接近成片的混合比例。
    /// 曲线接近直线时两种套法几乎一样，这张照片几乎不提供信息，靠很弱的先验停在原处附近
    mutating func fitAlpha(preview p: [SIMD3<Float>], final f: [SIMD3<Float>], weight w: [Float]) {
        let total = w.reduce(0, +)
        guard p.count == f.count, p.count == w.count, total > 1e-6 else { return }
        var num = 0.0, den = 0.0
        for i in 0..<p.count where w[i] > 0 {
            let d1 = perChannel(p[i]), d2 = lumaOnly(p[i])
            let dd = d1 - d2, df = f[i] - d2
            let wi = Double(w[i] / total)
            num += wi * Double((dd * df).sum())
            den += wi * Double((dd * dd).sum())
        }
        let n = (alphaNum ?? 0) * PreviewColorModel.decay + num
        let d = (alphaDen ?? 0) * PreviewColorModel.decay + den
        let lam = 1e-4
        alphaNum = n
        alphaDen = d
        alpha = Float(min(max((n + lam * 0.5) / (d + lam), 0), 1))
    }

    /// 有按颜色校准时用的 3D LUT（CIColorCubeWithColorSpace，sRGB 编码，红色变化最快）：
    /// 亮度曲线 + 增益 → Oklab 里按色相校正色度 → 回到 sRGB
    func cubeData(size n: Int = 25) -> Data {
        var values = [Float]()
        values.reserveCapacity(n * n * n * 4)
        let p = hue ?? PreviewColorModel.identityParams
        let step = 1 / Float(n - 1)
        for b in 0..<n {
            for g in 0..<n {
                for r in 0..<n {
                    let v = SIMD3<Float>(Float(r) * step, Float(g) * step, Float(b) * step)
                    let edge = min(min(v.x, v.y, v.z), 1 - max(v.x, v.y, v.z))
                    let t = toneMapped(v)
                    let o = PreviewColorModel.applyForCube(PreviewColorModel.oklabFromEncoded(t), params: p, edge: edge)
                    let c = PreviewColorModel.encodedFromOklab(o)
                    values.append(c.x); values.append(c.y); values.append(c.z); values.append(1)
                }
            }
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    /// CIColorCurves 需要的数据：64 个 RGB 浮点三元组
    func curvesData(entries: Int = 64) -> Data {
        var values = [Float]()
        values.reserveCapacity(entries * 3)
        for i in 0..<entries {
            let v = value(at: Float(i) / Float(entries - 1))
            values.append(ColorMath.clamp01(v * gains[0]))
            values.append(ColorMath.clamp01(v * gains[1]))
            values.append(ColorMath.clamp01(v * gains[2]))
        }
        return values.withUnsafeBufferPointer { Data(buffer: $0) }
    }
}

/// 取景框曝光修正表（按光线强弱分档）。
///
/// 为什么需要：光线很暗时，系统会给取景视频额外提亮（RAW 没有这一步），取景框会比成片亮好几档
/// （实测暗室里约 3 档）。这种差别是“曝光”上的，不能靠校准曲线修（曲线每次最多修 0.12，而且是所有光线共用的）。
/// 所以按“光线有多暗”分档记录：每拍一张，比较拍照那一刻取景帧和成片的中间调亮度，差多少就记到那一档里，
/// 之后在同样暗的环境下，取景框直接少（或多）这么多曝光。正常光线下两者一致，不会记录任何东西。
///
/// 光线档位 = log2(ISO × 快门时间) + 相机已经“不够亮”的程度（-exposureTargetOffset），越暗数值越大。
struct ExposureOffsetTable: Codable, Equatable {
    /// 档位（1 EV 一档）→ 修正量（EV）
    var offsets: [Int: Float] = [:]

    var isEmpty: Bool { offsets.isEmpty }

    /// 某个光线档位应当使用的修正量：附近已记录档位的加权平均，离开记录 2 档以外逐渐归零
    func value(at key: Float) -> Float {
        var sum: Float = 0, wsum: Float = 0
        for (b, v) in offsets {
            let w = max(0, 1 - abs(key - Float(b)) / 2)
            sum += w * v
            wsum += w
        }
        // 只用来压暗（取景比成片亮的情况）。旧版本可能记下过正值，这里一律不用
        return wsum > 0 ? min(sum / max(wsum, 1), 0) : 0
    }

    /// 记录一次：拍照时取景框用的修正是 value(at:)，实际还差 delta
    mutating func learn(key: Float, delta: Float) {
        let b = Int(key.rounded())
        let desired = value(at: key) + delta
        let old = offsets[b] ?? value(at: key)
        offsets[b] = min(max(old + 0.7 * (desired - old), -4), 0)
    }
}

final class CalibrationStore {
    // 旧亮度模型包含冲洗时的场景增益。保留分镜头颜色模型，从视频和 RAW 的新响应重学亮度。
    private let key = "previewCalibration.v4"
    private let exposureKey = "previewExposureOffsets.v4"
    private var map: [String: CalibrationCurve] = [:]
    private var exposure: [String: ExposureOffsetTable] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: CalibrationCurve].self, from: data) {
            map = decoded
        } else if let data = (UserDefaults.standard.data(forKey: "previewCalibration.v3")
                    ?? UserDefaults.standard.data(forKey: "previewCalibration.v2")),
                  let old = try? JSONDecoder().decode([String: CalibrationCurve].self, from: data) {
            map = old.mapValues { saved in
                var fresh = saved
                fresh.curve = CalibrationCurve.identity.curve
                fresh.alpha = nil
                fresh.alphaNum = nil
                fresh.alphaDen = nil
                return fresh
            }
            UserDefaults.standard.set(try? JSONEncoder().encode(map), forKey: key)
        }
        if let data = UserDefaults.standard.data(forKey: exposureKey),
           let decoded = try? JSONDecoder().decode([String: ExposureOffsetTable].self, from: data) {
            exposure = decoded
        }
    }

    func exposureTable(for lensKey: String) -> ExposureOffsetTable {
        exposure[lensKey] ?? ExposureOffsetTable()
    }

    /// 曝光差多大才算“曝光不一致”（而不是普通的曲线差异）
    static let exposureMismatchEV: Float = 0.35

    /// 比较取景帧和成片的中间调亮度，返回差多少 EV（成片比取景框亮为正）；太黑无法比较时返回 nil
    static func exposureDelta(preview: ImageStats, final: ImageStats) -> Float? {
        let p = ColorMath.srgbToLinear(preview.quantile(0.5))
        let f = ColorMath.srgbToLinear(final.quantile(0.5))
        guard p > 3e-4, f > 3e-4 else { return nil }
        return log2f(f / p)
    }

    /// 记录曝光差。返回 true 表示这次是“曝光不一致”，调用方不要再用它更新校准曲线。
    @discardableResult
    func updateExposure(lensKey: String, exposureKey key: Float, delta: Float) -> Bool {
        guard key.isFinite, abs(key) < 32, delta.isFinite else { return true }
        var table = exposureTable(for: lensKey)
        let big = abs(delta) >= Self.exposureMismatchEV
        // 只有“取景框比成片亮”才新建记录；已有记录的档位可以双向微调（但不会超过 0）。
        // 取景框偏暗、或者差别很小的普通情况：什么都不记
        let exists = table.offsets[Int(key.rounded())] != nil
        guard delta <= -Self.exposureMismatchEV || exists else { return big }
        table.learn(key: key, delta: delta)
        exposure[lensKey] = table
        if let data = try? JSONEncoder().encode(exposure) {
            UserDefaults.standard.set(data, forKey: exposureKey)
        }
        return big
    }

    func curve(for lensKey: String) -> CalibrationCurve {
        map[lensKey] ?? .identity
    }

    var totalSamples: Int { map.values.reduce(0) { $0 + $1.count } }

    func reset() {
        map = [:]
        exposure = [:]
        UserDefaults.standard.removeObject(forKey: exposureKey)
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(map) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    @discardableResult
    func update(lensKey: String, preview: ImageStats, final: ImageStats, updateColor: Bool) -> CalibrationCurve {
        let old = curve(for: lensKey)
        let qs: [Float] = [0.02, 0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95, 0.98]
        var pts: [(x: Float, y: Float)] = qs.map { (preview.quantile($0), final.quantile($0)) }
        pts.sort { $0.x < $1.x }

        // 合并过近的点
        var merged: [(x: Float, y: Float)] = []
        for p in pts {
            if let last = merged.last, p.x - last.x < 0.01 {
                merged[merged.count - 1] = ((last.x + p.x) / 2, (last.y + p.y) / 2)
            } else {
                merged.append(p)
            }
        }
        // 单次校正幅度限制 ±0.12，并保证单调
        var xs: [Float] = [0]
        var ys: [Float] = [0]
        for p in merged where p.x > 0.005 && p.x < 0.995 {
            let y = min(max(p.y, p.x - 0.12), p.x + 0.12)
            xs.append(p.x)
            ys.append(max(y, (ys.last ?? 0) + 0.002))
        }
        xs.append(1)
        ys.append(max(1, (ys.last ?? 0) + 0.002))
        ys[ys.count - 1] = 1
        for i in stride(from: ys.count - 2, through: 0, by: -1) where ys[i] >= ys[i + 1] {
            ys[i] = ys[i + 1] - 0.002
        }

        let fresh = (0...32).map { Self.monotoneCubic(xs: xs, ys: ys, at: Float($0) / 32) }
        let w: Float = old.count == 0 ? 0.6 : 0.4
        var blended = (0...32).map { i -> Float in
            let x = Float(i) / 32
            let v = old.curve[i] * (1 - w) + fresh[i] * w
            return min(max(v, x - 0.12), x + 0.12)
        }
        blended[0] = max(0, blended[0])
        for i in 1..<blended.count { blended[i] = max(blended[i], blended[i - 1]) }

        var result = CalibrationCurve(curve: blended, gains: old.gains, count: old.count + 1,
                                      hue: old.hue, normalA: old.normalA, normalB: old.normalB,
                                      alpha: old.alpha, alphaNum: old.alphaNum, alphaDen: old.alphaDen)
        if updateColor {
            if let cells = PreviewColorModel.pairCells(preview: preview, final: final) {
                // 先学亮度曲线的套法（用刚更新的曲线），再学按颜色校准
                result.fitAlpha(preview: cells.p, final: cells.f, weight: cells.w)
                // 按颜色校准：取景格子先过（刚更新的）亮度曲线和增益，再和成片格子在 Oklab 里配对
                let p = cells.p.map { PreviewColorModel.oklabFromEncoded(result.toneMapped($0)) }
                let f = cells.f.map(PreviewColorModel.oklabFromEncoded)
                if let fit = PreviewColorModel.update(preview: p, final: f, weight: cells.w,
                                                      oldA: old.normalA, oldB: old.normalB) {
                    result.hue = fit.params
                    result.normalA = fit.A
                    result.normalB = fit.B
                }
            } else if !old.hasColorModel {
                // 拿不到格子（不该发生）时退回旧做法：三通道增益
                let ratio = (0..<3).map { (final.mean[$0] + 0.01) / (preview.mean[$0] + 0.01) }
                let ly = 0.2126 * ratio[0] + 0.7152 * ratio[1] + 0.0722 * ratio[2]
                for c in 0..<3 {
                    let g = min(max(ratio[c] / max(ly, 1e-3), 0.92), 1.08)
                    result.gains[c] = old.gains[c] * (1 - w) + g * w
                }
            }
        }

        map[lensKey] = result
        save()
        return result
    }

    /// 色卡校准用：只更新按颜色校准，不动亮度曲线（色卡的亮度分布和真实照片完全不同）。
    /// 返回 false = 这张没配出足够的格子（太糊、过曝、太暗），什么都没改
    func updateColorOnly(lensKey: String, preview: ImageStats, final: ImageStats) -> Bool {
        var result = curve(for: lensKey)
        guard let cells = PreviewColorModel.pairCells(preview: preview, final: final) else { return false }
        let usable = cells.w.filter { $0 > 0.05 }.count
        guard usable >= 100 else { return false }
        let p = cells.p.map { PreviewColorModel.oklabFromEncoded(result.toneMapped($0)) }
        let f = cells.f.map(PreviewColorModel.oklabFromEncoded)
        guard let fit = PreviewColorModel.update(preview: p, final: f, weight: cells.w,
                                                 oldA: result.normalA, oldB: result.normalB) else { return false }
        result.hue = fit.params
        result.normalA = fit.A
        result.normalB = fit.B
        result.count += 1
        map[lensKey] = result
        save()
        return true
    }

    /// Fritsch–Carlson 单调三次插值：平滑、不过冲
    static func monotoneCubic(xs: [Float], ys: [Float], at x: Float) -> Float {
        let n = xs.count
        guard n >= 2 else { return x }
        if x <= xs[0] { return ys[0] }
        if x >= xs[n - 1] { return ys[n - 1] }
        var d = [Float](repeating: 0, count: n - 1)
        for i in 0..<(n - 1) { d[i] = (ys[i + 1] - ys[i]) / max(xs[i + 1] - xs[i], 1e-6) }
        var m = [Float](repeating: 0, count: n)
        m[0] = d[0]
        m[n - 1] = d[n - 2]
        for i in 1..<(n - 1) { m[i] = d[i - 1] * d[i] <= 0 ? 0 : (d[i - 1] + d[i]) / 2 }
        for i in 0..<(n - 1) {
            if d[i] == 0 { m[i] = 0; m[i + 1] = 0; continue }
            let a = m[i] / d[i], b = m[i + 1] / d[i]
            let s = a * a + b * b
            if s > 9 {
                let t = 3 / sqrtf(s)
                m[i] = t * a * d[i]
                m[i + 1] = t * b * d[i]
            }
        }
        var k = 0
        while k < n - 2 && x > xs[k + 1] { k += 1 }
        let h = xs[k + 1] - xs[k]
        let t = (x - xs[k]) / h
        let t2 = t * t, t3 = t2 * t
        return (2 * t3 - 3 * t2 + 1) * ys[k] + (t3 - 2 * t2 + t) * h * m[k]
            + (-2 * t3 + 3 * t2) * ys[k + 1] + (t3 - t2) * h * m[k + 1]
    }
}
