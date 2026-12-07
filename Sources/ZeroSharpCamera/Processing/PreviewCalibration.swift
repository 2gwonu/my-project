import Foundation

/// 取景框自动校准曲线。
///
/// 每拍一张照片，比较“按下快门那一刻的取景帧”与“最终成片”（都在套完 LUT、加颗粒之前取样）的
/// 亮度直方图和平均色彩，求出一条单调、平滑的校正曲线 + 三通道增益，与历史结果加权平均后保存。
/// 之后的取景画面都会套用这条曲线，越拍越接近成片。每颗镜头分开校准。
struct CalibrationCurve: Codable, Equatable {
    /// 33 个采样点，x = i / 32（sRGB 编码亮度）
    var curve: [Float]
    var gains: [Float]
    var count: Int

    static let identity = CalibrationCurve(curve: (0...32).map { Float($0) / 32 }, gains: [1, 1, 1], count: 0)

    var isIdentity: Bool { count == 0 }

    func value(at x: Float) -> Float {
        let t = min(max(x, 0), 1) * 32
        let i = min(Int(t), 31)
        let f = t - Float(i)
        return curve[i] + (curve[i + 1] - curve[i]) * f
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

final class CalibrationStore {
    private let key = "previewCalibration.v1"
    private var map: [String: CalibrationCurve] = [:]

    init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: CalibrationCurve].self, from: data) {
            map = decoded
        }
    }

    func curve(for lensKey: String) -> CalibrationCurve {
        map[lensKey] ?? .identity
    }

    var totalSamples: Int { map.values.reduce(0) { $0 + $1.count } }

    func reset() {
        map = [:]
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

        var gains = old.gains
        if updateColor {
            let ratio = (0..<3).map { (final.mean[$0] + 0.01) / (preview.mean[$0] + 0.01) }
            let ly = 0.2126 * ratio[0] + 0.7152 * ratio[1] + 0.0722 * ratio[2]
            for c in 0..<3 {
                let g = min(max(ratio[c] / max(ly, 1e-3), 0.92), 1.08)
                gains[c] = old.gains[c] * (1 - w) + g * w
            }
        }

        let result = CalibrationCurve(curve: blended, gains: gains, count: old.count + 1)
        map[lensKey] = result
        save()
        return result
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
