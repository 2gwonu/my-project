import Foundation

/// 取景框“按颜色分别校准”的模型（每颗镜头一套，存在 CalibrationCurve 里）。
///
/// 为什么需要：取景框来自系统视频流，苹果在视频流里已经调过色（色彩、饱和度，前置还可能单独处理肤色），
/// 成片则是 RAW 直接冲洗。两者的差别不一定是“整体偏色”，可能只有某些颜色（比如肤色）不一样。
/// 原来的校准只有一条亮度曲线 + 三通道增益，修不了这种差别。
///
/// 做法（在电脑上用 MIT-Adobe FiveK 的 398 张参考场景模拟验证过，见 README）：
///  1. 每拍一张，把“按快门那一刻的取景帧”和“成片”（长边约 240 像素的小图）先对齐（±4 像素内找最吻合的位移），
///     再切成约 40×30 个小格，一格一格配对（纹理多的格子对残余错位敏感，权重低；过曝和太暗的格子不用）；
///  2. 在 Oklab（感知均匀的色彩空间）里，把每个格子的颜色写成 亮度 + 色度向量 (a, b)；
///     亮度交给原来的亮度曲线，这里只管色度：成片色度 ≈ z(色相) × 取景色度 + 整体偏色，
///     z 是随色相平滑变化的复数（大小 = 饱和度倍数，角度 = 色相偏转），用 18 个色相上的值插值；
///  3. 每张照片的配对累加进最小二乘方程（旧照片的权重每拍一张乘 0.97，慢慢淡出），
///     解的时候加两个约束：没有数据的色相保持不变（向“不校正”收缩），相邻色相不能差太多（平滑）；
///  4. 安全限幅：饱和度倍数 0.6…1.7，色相偏转最多 ±20°，整体偏色最多 0.03（Oklab 单位）。
/// 只影响取景框，不影响照片。
enum PreviewColorModel {
    static let hueCount = 18
    static let sigmaDeg: Float = 15
    static var paramCount: Int { 2 * hueCount + 2 }
    /// 每拍一张，旧数据的权重乘这个数。苹果视频流和 RAW 的差别对每颗镜头是固定的，所以记得久一点（约 33 张）：
    /// 不常拍到的颜色（比如饱和的绿、青）证据积累得慢，记得太短会被忘掉（模拟：0.9 时 40 张后绿色块色差 1.5，0.97 时 0.8）
    static let decay: Double = 0.97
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

    /// 用在取景 3D LUT 的一个格点上：和 apply 一样，但取景颜色贴着色域边缘时，“降饱和”只做一部分。
    ///
    /// 原因：取景比成片浓时，最鲜艳的颜色在取景里已经被色域截断（比如黄色的蓝通道被压到 0），
    /// 截断后的色度比“成片 × 倍数”小，再按同样的倍数降饱和就会降过头（模拟：黄色 1.3 倍浓时，
    /// 色卡黄色块色差从 2.2 变成 3.5，反而更差）。成片的真实色度在“按倍数降”和“不降”之间，
    /// 所以越贴边，降的幅度越往“不降”靠。只放松降饱和；加饱和、色相偏转、整体偏色照常。
    /// - Parameter edge: 取景颜色离色域边缘的距离（sRGB 编码值里 min(最小通道, 1 − 最大通道)）
    static func applyForCube(_ o: SIMD3<Float>, params p: [Float], edge: Float) -> SIMD3<Float> {
        let n = hueCount
        guard p.count == paramCount else { return o }
        let a = o.y, b = o.z
        let w = weights(hueDeg: atan2f(b, a) * 180 / .pi)
        var zr: Float = 0, zi: Float = 0
        for k in 0..<n {
            zr += w[k] * p[k]
            zi += w[k] * p[n + k]
        }
        let mag = (zr * zr + zi * zi).squareRoot()
        if mag < 1, mag > 1e-6 {
            let s = max(0, min(1, 1 - edge / edgeBand)) * edgeRelax
            let scale = (mag + (1 - mag) * s) / mag
            zr *= scale; zi *= scale
        }
        return SIMD3<Float>(o.x, zr * a - zi * b + p[2 * n], zr * b + zi * a + p[2 * n + 1])
    }

    /// 贴边放松的范围和程度（模拟里挑的，见 README）
    static let edgeBand: Float = 0.06
    static let edgeRelax: Float = 0.5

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

    // MARK: 对齐 + 格子

    /// 取景帧和成片之间的错位（按快门到真正曝光之间的手抖、快门延迟）最多找 ±4 像素（长边 240 像素时）
    static let searchRadius = 4

    /// 把取景帧 / 成片的统计小图先对齐，再配对成格子：返回 (取景格平均, 成片格平均, 权重)，都是 sRGB 编码 0…1。
    ///
    /// 为什么要对齐：模拟里只要错位 2 个像素，就算取景和成片颜色完全一样，学出来的校准也会把鲜艳的蓝、紫、红
    /// 调淡 3–6%（色差最多 0.76）——错位让每格的配对带上误差，最小二乘会把倍数往小里估。
    /// 先在 ±4 像素里找让两张图亮度最吻合的整像素位移（去掉平均亮度后的平均绝对差最小），只用重叠部分，
    /// 整像素错位时这个误差降到 0。
    static func pairCells(preview: ImageStats, final: ImageStats) -> (p: [SIMD3<Float>], f: [SIMD3<Float>], w: [Float])? {
        guard let pb = preview.pixels, let fb = final.pixels,
              let pw = preview.width, let ph = preview.height, let fw = final.width, let fh = final.height,
              pb.count == pw * ph * 4, fb.count == fw * fh * 4 else { return nil }
        // 两边都是从 4:3 缩到长边约 240，尺寸最多差 1 像素：取共同部分
        let w = min(pw, fw), h = min(ph, fh)
        let r = searchRadius
        guard w > 4 * r + 2 * cellSize, h > 4 * r + 2 * cellSize else { return nil }
        func lumaPlane(_ b: [UInt8], _ rowPixels: Int) -> [Float] {
            var out = [Float](repeating: 0, count: w * h)
            for y in 0..<h {
                for x in 0..<w {
                    let i = (y * rowPixels + x) * 4
                    out[y * w + x] = (0.2126 * Float(b[i]) + 0.7152 * Float(b[i + 1]) + 0.0722 * Float(b[i + 2])) / 255
                }
            }
            return out
        }
        let lp = lumaPlane(pb, pw), lf = lumaPlane(fb, fw)

        // 位移 (dy, dx)：取景的 (y + dy, x + dx) 对应成片的 (y, x)（和模拟脚本相同的约定）
        var best: (e: Float, dy: Int, dx: Int) = (.infinity, 0, 0)
        for dy in -r...r {
            for dx in -r...r {
                let py0 = max(dy, 0), px0 = max(dx, 0), fy0 = max(-dy, 0), fx0 = max(-dx, 0)
                let oh = h - abs(dy), ow = w - abs(dx)
                var sp: Float = 0, sf: Float = 0
                for y in 0..<oh {
                    let rp = (py0 + y) * w + px0, rf = (fy0 + y) * w + fx0
                    for x in 0..<ow { sp += lp[rp + x]; sf += lf[rf + x] }
                }
                let n = Float(oh * ow)
                let mp = sp / n, mf = sf / n
                var e: Float = 0
                for y in 0..<oh {
                    let rp = (py0 + y) * w + px0, rf = (fy0 + y) * w + fx0
                    for x in 0..<ow { e += abs((lp[rp + x] - mp) - (lf[rf + x] - mf)) }
                }
                e /= n
                if e < best.e { best = (e, dy, dx) }
            }
        }
        let dy = best.dy, dx = best.dx
        let py0 = max(dy, 0), px0 = max(dx, 0), fy0 = max(-dy, 0), fx0 = max(-dx, 0)
        let oh = h - abs(dy), ow = w - abs(dx)

        // 重叠部分切成 6×6 的小格：每格平均色和亮度标准差（纹理多少）
        let cs = cellSize
        let gw = ow / cs, gh = oh / cs
        guard gw > 0, gh > 0 else { return nil }
        let inv: Float = 1 / Float(cs * cs)
        func cell(_ b: [UInt8], _ rowPixels: Int, _ y0: Int, _ x0: Int) -> (SIMD3<Float>, Float) {
            var sr: Float = 0, sg: Float = 0, sb: Float = 0, sy: Float = 0, syy: Float = 0
            for y in y0..<(y0 + cs) {
                var i = (y * rowPixels + x0) * 4
                for _ in 0..<cs {
                    let rr = Float(b[i]) / 255, gg = Float(b[i + 1]) / 255, bb = Float(b[i + 2]) / 255
                    let l = 0.2126 * rr + 0.7152 * gg + 0.0722 * bb
                    sr += rr; sg += gg; sb += bb; sy += l; syy += l * l
                    i += 4
                }
            }
            let m = sy * inv
            return (SIMD3<Float>(sr * inv, sg * inv, sb * inv), max(syy * inv - m * m, 0).squareRoot())
        }
        var p: [SIMD3<Float>] = [], f: [SIMD3<Float>] = [], wt: [Float] = []
        p.reserveCapacity(gw * gh); f.reserveCapacity(gw * gh); wt.reserveCapacity(gw * gh)
        for gy in 0..<gh {
            for gx in 0..<gw {
                let (a, sa) = cell(pb, pw, py0 + gy * cs, px0 + gx * cs)
                let (b, sb) = cell(fb, fw, fy0 + gy * cs, fx0 + gx * cs)
                let ok = a.max() < 0.96 && b.max() < 0.96
                    && ColorMath.dot3(a, ColorMath.luma709) > 0.03 && ColorMath.dot3(b, ColorMath.luma709) > 0.03
                p.append(a); f.append(b)
                // 纹理多的格子（边缘、细节）对一两个像素的残余错位最敏感，权重低
                wt.append(ok ? expf(-(sa + sb) / 0.03) : 0)
            }
        }
        return (p, f, wt)
    }
}
