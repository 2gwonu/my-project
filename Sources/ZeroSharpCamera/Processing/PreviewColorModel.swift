import Foundation

/// 取景框“按颜色分别校准”的模型（每颗镜头一套，存在 CalibrationCurve 里）。
///
/// 为什么需要：取景框来自系统视频流，苹果在视频流里已经调过色（色彩、饱和度，前置还可能单独处理肤色），
/// 成片则是 RAW 直接冲洗。两者的差别不一定是“整体偏色”，可能只有某些颜色（比如肤色）不一样。
/// 原来的校准只有一条亮度曲线 + 三通道增益，修不了这种差别。
///
/// 做法（在电脑上用 MIT-Adobe FiveK 的 398 张参考场景模拟验证过，见 README）：
///  1. 每拍一张，把“按快门那一刻的取景帧”和“成片”都缩成 40×30 个小格，一格一格配对
///     （画面边缘、纹理多的格子权重低：两张图有一两个像素的错位时，平坦的格子才可靠；过曝和太暗的格子不用）；
///  2. 在 Oklab（感知均匀的色彩空间）里，把每个格子的颜色写成 亮度 + 色度向量 (a, b)；
///     亮度交给原来的亮度曲线，这里只管色度：成片色度 ≈ z(色相) × 取景色度 + 整体偏色，
///     z 是随色相平滑变化的复数（大小 = 饱和度倍数，角度 = 色相偏转），用 18 个色相上的值插值；
///  3. 每张照片的配对累加进最小二乘方程（旧照片的权重每拍一张乘 0.9，慢慢淡出），
///     解的时候加两个约束：没有数据的色相保持不变（向“不校正”收缩），相邻色相不能差太多（平滑）；
///  4. 安全限幅：饱和度倍数 0.6…1.7，色相偏转最多 ±20°，整体偏色最多 0.03（Oklab 单位）。
/// 只影响取景框，不影响照片。
enum PreviewColorModel {
    static let hueCount = 18
    static let sigmaDeg: Float = 15
    static var paramCount: Int { 2 * hueCount + 2 }
    /// 每拍一张，旧数据的权重乘这个数
    static let decay: Double = 0.9
    /// 向“不校正”收缩的强度、相邻色相的平滑强度（单位：每张照片权重总和为 1 时的 色度² 量级）
    static let ridge: Double = 2e-5
    static let smooth: Double = 2e-5
    static let cellSize = 6

    // MARK: Oklab（输入输出都是线性 sRGB）

    static func oklab(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let l = 0.4122214708 * c.x + 0.5363325363 * c.y + 0.0514459929 * c.z
        let m = 0.2119034982 * c.x + 0.6806995451 * c.y + 0.1073969566 * c.z
        let s = 0.0883024619 * c.x + 0.2817188376 * c.y + 0.6299787005 * c.z
        let l3 = cbrtf(max(l, 0)), m3 = cbrtf(max(m, 0)), s3 = cbrtf(max(s, 0))
        return SIMD3<Float>(0.2104542553 * l3 + 0.7936177850 * m3 - 0.0040720468 * s3,
                            1.9779984951 * l3 - 2.4285922050 * m3 + 0.4505937099 * s3,
                            0.0259040371 * l3 + 0.7827717662 * m3 - 0.8086757660 * s3)
    }

    static func linearFromOklab(_ o: SIMD3<Float>) -> SIMD3<Float> {
        let l3 = o.x + 0.3963377774 * o.y + 0.2158037573 * o.z
        let m3 = o.x - 0.1055613458 * o.y - 0.0638541728 * o.z
        let s3 = o.x - 0.0894841775 * o.y - 1.2914855480 * o.z
        let l = l3 * l3 * l3, m = m3 * m3 * m3, s = s3 * s3 * s3
        return SIMD3<Float>( 4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s,
                            -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s,
                            -0.0041960863 * l - 0.7034186147 * m + 1.7076926812 * s)
    }

    static func oklabFromEncoded(_ v: SIMD3<Float>) -> SIMD3<Float> {
        oklab(ColorMath.srgbToLinear3(v))
    }

    static func encodedFromOklab(_ o: SIMD3<Float>) -> SIMD3<Float> {
        let c = ColorMath.linearToSRGB3(linearFromOklab(o))
        return SIMD3<Float>(ColorMath.clamp01(c.x), ColorMath.clamp01(c.y), ColorMath.clamp01(c.z))
    }

    // MARK: 色相插值权重（周期高斯，归一化：全部为 1 时 = 不校正）

    static func weights(hueDeg h: Float) -> [Float] {
        var w = [Float](repeating: 0, count: hueCount)
        var sum: Float = 0
        for k in 0..<hueCount {
            let c = Float(k) * 360 / Float(hueCount)
            var d = (h - c).truncatingRemainder(dividingBy: 360)
            if d > 180 { d -= 360 } else if d < -180 { d += 360 }
            let e = expf(-0.5 * (d / sigmaDeg) * (d / sigmaDeg))
            w[k] = e
            sum += e
        }
        let inv = 1 / max(sum, 1e-12)
        for k in 0..<hueCount { w[k] *= inv }
        return w
    }

    /// 把模型用在一个 Oklab 颜色上（亮度不变）
    static func apply(_ o: SIMD3<Float>, params p: [Float]) -> SIMD3<Float> {
        let n = hueCount
        guard p.count == paramCount else { return o }
        let a = o.y, b = o.z
        let h = atan2f(b, a) * 180 / .pi
        let w = weights(hueDeg: h)
        var zr: Float = 0, zi: Float = 0
        for k in 0..<n {
            zr += w[k] * p[k]
            zi += w[k] * p[n + k]
        }
        return SIMD3<Float>(o.x, zr * a - zi * b + p[2 * n], zr * b + zi * a + p[2 * n + 1])
    }

    static var identityParams: [Float] {
        [Float](repeating: 1, count: hueCount) + [Float](repeating: 0, count: hueCount + 2)
    }

    // MARK: 学习

    /// 一张照片的格子配对 → 累加进方程 → 解出新参数。
    /// - Parameters:
    ///   - preview / final: 每格的 Oklab 颜色（取景格子已经过亮度曲线和三通道增益）
    ///   - weight: 每格的权重（≥ 0）
    /// - Returns: 新的 (参数, 方程 A, 方程 B)；数据不够时返回 nil
    static func update(preview: [SIMD3<Float>], final: [SIMD3<Float>], weight: [Float],
                       oldA: [Double]?, oldB: [Double]?) -> (params: [Float], A: [Double], B: [Double])? {
        let n = hueCount, np = paramCount
        let total = weight.reduce(0, +)
        guard preview.count == final.count, preview.count == weight.count, total > 1e-6 else { return nil }
        var A = (oldA?.count == np * np) ? oldA!.map { $0 * decay } : [Double](repeating: 0, count: np * np)
        var B = (oldB?.count == np) ? oldB!.map { $0 * decay } : [Double](repeating: 0, count: np)

        var jr = [Double](repeating: 0, count: np)
        var ji = [Double](repeating: 0, count: np)
        for i in 0..<preview.count where weight[i] > 0 {
            let wi = Double(weight[i] / total)
            let a = preview[i].y, b = preview[i].z
            let f = weights(hueDeg: atan2f(b, a) * 180 / .pi)
            // 实部：Σ f_k (x_k a − y_k b) + c_a = 成片 a；虚部：Σ f_k (x_k b + y_k a) + c_b = 成片 b
            for k in 0..<n {
                jr[k] = Double(f[k] * a);  jr[n + k] = Double(-f[k] * b)
                ji[k] = Double(f[k] * b);  ji[n + k] = Double(f[k] * a)
            }
            jr[2 * n] = 1; jr[2 * n + 1] = 0
            ji[2 * n] = 0; ji[2 * n + 1] = 1
            let ta = Double(final[i].y), tb = Double(final[i].z)
            for r in 0..<np {
                let jrr = jr[r] * wi, jir = ji[r] * wi
                if jrr == 0 && jir == 0 { continue }
                B[r] += jrr * ta + jir * tb
                for c in 0..<np { A[r * np + c] += jrr * jr[c] + jir * ji[c] }
            }
        }

        // 解 (A + ridge·I' + smooth·R) x = B + ridge·I'·x0
        var M = A
        var rhs = B
        let x0 = identityParams.map(Double.init)
        for r in 0..<np {
            // 整体偏色是绝对量（不随色度缩放），先验强 100 倍
            let lam = r >= 2 * n ? ridge * 100 : ridge
            M[r * np + r] += lam
            rhs[r] += lam * x0[r]
        }
        // 相邻色相差分的平滑项（实部、虚部各自一圈）
        for block in 0..<2 {
            for k in 0..<n {
                let i = block * n + k, j = block * n + (k + 1) % n
                M[i * np + i] += smooth; M[j * np + j] += smooth
                M[i * np + j] -= smooth; M[j * np + i] -= smooth
            }
        }
        guard let x = solve(M, rhs, n: np) else { return nil }

        // 安全限幅
        var p = [Float](repeating: 0, count: np)
        for k in 0..<n {
            let zr = x[k], zi = x[n + k]
            let mag = min(max((zr * zr + zi * zi).squareRoot(), 0.6), 1.7)
            let maxAng = 20.0 * Double.pi / 180
            let ang = min(max(atan2(zi, zr), -maxAng), maxAng)
            p[k] = Float(mag * cos(ang))
            p[n + k] = Float(mag * sin(ang))
        }
        p[2 * n] = Float(min(max(x[2 * n], -0.03), 0.03))
        p[2 * n + 1] = Float(min(max(x[2 * n + 1], -0.03), 0.03))
        return (p, A, B)
    }

    /// 高斯消元（部分主元），n 很小（38）
    private static func solve(_ a: [Double], _ b: [Double], n: Int) -> [Double]? {
        var m = a, v = b
        for col in 0..<n {
            var piv = col
            var best = abs(m[col * n + col])
            for r in (col + 1)..<n where abs(m[r * n + col]) > best {
                best = abs(m[r * n + col]); piv = r
            }
            guard best > 1e-18 else { return nil }
            if piv != col {
                for c in 0..<n { m.swapAt(col * n + c, piv * n + c) }
                v.swapAt(col, piv)
            }
            let d = m[col * n + col]
            for r in (col + 1)..<n {
                let f = m[r * n + col] / d
                if f == 0 { continue }
                for c in col..<n { m[r * n + c] -= f * m[col * n + c] }
                v[r] -= f * v[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = v[r]
            for c in (r + 1)..<n { s -= m[r * n + c] * x[c] }
            x[r] = s / m[r * n + r]
        }
        return x.allSatisfy { $0.isFinite } ? x : nil
    }

    // MARK: 格子

    /// 把取景帧 / 成片的统计小图配对成格子：返回 (取景格平均, 成片格平均, 权重)，都是 sRGB 编码 0…1
    static func pairCells(preview: ImageStats, final: ImageStats) -> (p: [SIMD3<Float>], f: [SIMD3<Float>], w: [Float])? {
        guard let pg = preview.grid, let fg = final.grid,
              let ps = preview.gridStd, let fs = final.gridStd,
              preview.gridWidth == final.gridWidth, preview.gridHeight == final.gridHeight,
              pg.count == fg.count, ps.count == fs.count, ps.count * 3 == pg.count, !ps.isEmpty else { return nil }
        var p: [SIMD3<Float>] = [], f: [SIMD3<Float>] = [], w: [Float] = []
        p.reserveCapacity(ps.count); f.reserveCapacity(ps.count); w.reserveCapacity(ps.count)
        for i in 0..<ps.count {
            let a = SIMD3<Float>(pg[3 * i], pg[3 * i + 1], pg[3 * i + 2])
            let b = SIMD3<Float>(fg[3 * i], fg[3 * i + 1], fg[3 * i + 2])
            let ok = a.max() < 0.96 && b.max() < 0.96
                && ColorMath.dot3(a, ColorMath.luma709) > 0.03 && ColorMath.dot3(b, ColorMath.luma709) > 0.03
            p.append(a); f.append(b)
            w.append(ok ? expf(-(ps[i] + fs[i]) / 0.03) : 0)
        }
        return (p, f, w)
    }
}
