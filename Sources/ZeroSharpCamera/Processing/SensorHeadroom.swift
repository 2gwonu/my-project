import Foundation
import simd

/// 把“场景线性、白平衡后的 Display P3 颜色”换算回传感器自己的 R/G/B（到顶 = 1），用来判断一个像素是不是真的快过曝。
///
/// 为什么需要：原生胶片算法在“快到顶”的地方让颜色往白色走（到顶后颜色已经不可信）。以前的判断是
/// “白平衡后的最大通道接近白点”，但白平衡会把传感器的红、蓝通道放大（iPhone 日光下红 ×2.4 左右），
/// 饱和的红色在白平衡后很容易超过白点，传感器其实还差得远——结果红车变粉（公开的 iPhone 15 Pro Max 样片：
/// 红车传感器 R 通道中位数只有上限的 41%，白平衡后的 P3 最大通道却是 1.06）。
///
/// 换算（DNG 规范 1.4 第 6 章“Mapping Camera Color Space to CIE XYZ Space”的正向关系）：
///   传感器 = ColorMatrix(T) · Bradford(D65 → 场景白点 W) · M(P3 → XYZ) · 颜色
/// - ColorMatrix(T)：DNG 里两个标定光源的 ColorMatrix1/2 按色温倒数插值（DNG 规范的做法）；
/// - W：解码器最终用的色温 T 对应的普朗克轨迹色度（Kim 等 2002 的三次近似，1667–25000K；色调 tint 忽略）；
/// - 最后除以“中性白的传感器值”的最大通道，使中性颜色到顶时最大通道 = 1，和以前的白点一致。
/// 在样片上检查过：用这条关系由色温反推的中性白和 DNG 记录的 AsShotNeutral 相差 0.0065。
enum SensorHeadroom {
    /// 读不到 DNG 色彩矩阵（或不是 DNG）时返回 nil，处理链按以前的方式判断
    static func matrix(dng: Data, temperature: Float) -> simd_float3x3? {
        guard let info = DNGColorInfo(data: dng) else { return nil }
        return matrix(info: info, temperature: temperature)
    }

    static func matrix(info: DNGColorInfo, temperature: Float) -> simd_float3x3? {
        let T = Double(max(1667, min(25000, temperature)))
        let cm = info.colorMatrix(at: T)
        let (x, y) = planckXY(T)
        let W = SIMD3<Double>(x / y, 1, (1 - x - y) / y)
        let D65 = SIMD3<Double>(0.3127 / 0.3290, 1, (1 - 0.3127 - 0.3290) / 0.3290)
        let n = cm * W
        let nMax = max(n.x, max(n.y, n.z))
        guard nMax > 1e-6 else { return nil }
        let a = cm * bradford(from: D65, to: W) * p3ToXYZ * (1 / nMax)
        return simd_float3x3(columns: (SIMD3<Float>(a.columns.0), SIMD3<Float>(a.columns.1), SIMD3<Float>(a.columns.2)))
    }

    // 线性 Display P3（D65）→ XYZ
    private static let p3ToXYZ = simd_double3x3(rows: [
        SIMD3(0.4865709, 0.2656677, 0.1982173),
        SIMD3(0.2289746, 0.6917385, 0.0792869),
        SIMD3(0.0000000, 0.0451134, 1.0439444)
    ])

    private static let bradfordM = simd_double3x3(rows: [
        SIMD3(0.8951, 0.2664, -0.1614),
        SIMD3(-0.7502, 1.7135, 0.0367),
        SIMD3(0.0389, -0.0685, 1.0296)
    ])

    private static func bradford(from src: SIMD3<Double>, to dst: SIMD3<Double>) -> simd_double3x3 {
        let a = bradfordM * src, b = bradfordM * dst
        let d = simd_double3x3(diagonal: b / a)
        return bradfordM.inverse * d * bradfordM
    }

    /// 普朗克轨迹色度（Kim, Kang, Kim, Lee 2002，三次样条近似）
    static func planckXY(_ T: Double) -> (Double, Double) {
        let x: Double
        if T <= 4000 {
            x = -0.2661239e9 / (T * T * T) - 0.2343589e6 / (T * T) + 0.8776956e3 / T + 0.179910
        } else {
            x = -3.0258469e9 / (T * T * T) + 2.1070379e6 / (T * T) + 0.2226347e3 / T + 0.240390
        }
        let y: Double
        if T <= 2222 {
            y = -1.1063814 * x * x * x - 1.34811020 * x * x + 2.18555832 * x - 0.20219683
        } else if T <= 4000 {
            y = -0.9549476 * x * x * x - 1.37418593 * x * x + 2.09137015 * x - 0.16748867
        } else {
            y = 3.0817580 * x * x * x - 5.87338670 * x * x + 3.75112997 * x - 0.37001483
        }
        return (x, y)
    }
}

/// DNG 里和颜色有关的几个标签（只读第一个 IFD：ColorMatrix1/2、CalibrationIlluminant1/2）
struct DNGColorInfo: Codable, Equatable {
    /// 按行存的 3×3（可以存进设置，取景框用最近一张同镜头 DNG 的矩阵）
    let m1: [Double]
    let m2: [Double]?
    let temp1: Double
    let temp2: Double?

    var cm1: simd_double3x3 { Self.mat(m1) }
    var cm2: simd_double3x3? { m2.map(Self.mat) }
    private static func mat(_ v: [Double]) -> simd_double3x3 {
        simd_double3x3(rows: [SIMD3(v[0], v[1], v[2]), SIMD3(v[3], v[4], v[5]), SIMD3(v[6], v[7], v[8])])
    }

    /// EXIF 光源代码 → 色温（DNG 规范用的值）
    private static let illuminantTemp: [Int: Double] = [
        1: 5500, 2: 4200, 3: 2856, 4: 5500, 9: 5500, 10: 6500, 11: 7500, 12: 6430, 13: 5000,
        14: 4150, 15: 3450, 17: 2856, 18: 4874, 19: 6774, 20: 5503, 21: 6504, 22: 7504, 23: 5003, 24: 3200
    ]

    init?(data: Data) {
        let b = [UInt8](data.prefix(1 << 20))   // 标签都在文件开头（Apple 的 DNG 里 IFD0 在前 64 KB 内）
        guard b.count > 16 else { return nil }
        let little: Bool
        if b[0] == 0x49 && b[1] == 0x49 { little = true } else if b[0] == 0x4D && b[1] == 0x4D { little = false } else { return nil }
        func u16(_ o: Int) -> Int? {
            guard o >= 0, o + 2 <= b.count else { return nil }
            return little ? Int(b[o]) | Int(b[o + 1]) << 8 : Int(b[o]) << 8 | Int(b[o + 1])
        }
        func u32(_ o: Int) -> Int? {
            guard o >= 0, o + 4 <= b.count else { return nil }
            let v = little
                ? UInt32(b[o]) | UInt32(b[o + 1]) << 8 | UInt32(b[o + 2]) << 16 | UInt32(b[o + 3]) << 24
                : UInt32(b[o]) << 24 | UInt32(b[o + 1]) << 16 | UInt32(b[o + 2]) << 8 | UInt32(b[o + 3])
            return Int(v)
        }
        guard let ifd = u32(4), let count = u16(ifd), count < 1000 else { return nil }
        var mats: [Int: [Double]] = [:]
        var ill: [Int: Int] = [:]
        for i in 0..<count {
            let e = ifd + 2 + 12 * i
            guard let tag = u16(e), let type = u16(e + 2), let n = u32(e + 4) else { return nil }
            if (tag == 50721 || tag == 50722), type == 10, n == 9, let off = u32(e + 8) {
                var v = [Double]()
                for k in 0..<9 {
                    guard let num = u32(off + 8 * k), let den = u32(off + 8 * k + 4) else { return nil }
                    let sn = Double(Int32(bitPattern: UInt32(num))), sd = Double(Int32(bitPattern: UInt32(den)))
                    v.append(sd == 0 ? 0 : sn / sd)
                }
                mats[tag] = v
            } else if tag == 50778 || tag == 50779, let v = u16(e + 8) {
                ill[tag] = v
            }
        }
        guard let a = mats[50721] else { return nil }
        m1 = a
        m2 = mats[50722]
        temp1 = Self.illuminantTemp[ill[50778] ?? 21] ?? 6504
        temp2 = m2 == nil ? nil : (Self.illuminantTemp[ill[50779] ?? 21] ?? 6504)
    }

    /// 每颗镜头最近一张 DNG 的颜色矩阵（取景框用；镜头的矩阵是固定的，随拍摄更新只是为了跟上系统更新）
    static func stored(lens key: String) -> DNGColorInfo? {
        guard let d = UserDefaults.standard.data(forKey: "sensorColor." + key) else { return nil }
        return try? JSONDecoder().decode(DNGColorInfo.self, from: d)
    }

    static func store(_ info: DNGColorInfo, lens key: String) {
        if let d = try? JSONEncoder().encode(info) { UserDefaults.standard.set(d, forKey: "sensorColor." + key) }
    }

    /// 按色温倒数在两个标定光源之间插值（DNG 规范 6.2）
    func colorMatrix(at T: Double) -> simd_double3x3 {
        guard let cm2, let temp2, abs(temp2 - temp1) > 1 else { return cm1 }
        var (a, ta, b, tb) = (cm1, temp1, cm2, temp2)
        if ta > tb { (a, ta, b, tb) = (b, tb, a, ta) }
        if T <= ta { return a }
        if T >= tb { return b }
        let w = (1 / T - 1 / tb) / (1 / ta - 1 / tb)
        return a * w + b * (1 - w)
    }
}
