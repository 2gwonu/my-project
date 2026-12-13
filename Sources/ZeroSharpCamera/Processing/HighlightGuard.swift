import Foundation

/// 高光优先测光（本 App 自己的算法）：拍摄时保护高光，“宁暗勿曝”。
///
/// 为什么需要：RAW 里过曝的地方（天空、白墙、灯光照亮的脸）数据直接到顶，后期怎么拉都救不回来；
/// 欠一点曝光只是暗部噪点稍多，冲洗时自动亮度会把整体亮度补回来。专业摄影师拍 RAW 的通行做法就是
/// “按高光曝光”。系统自动曝光是按整体亮度测的，不管高光，所以这里在它上面加一层：
///
///  1. 测量：每秒约 5 次，看取景画面（相机视频流，缩小到 240 像素）里有多少像素已经到顶（任一通道 ≥ 250/255）；
///  2. 小亮点不管：到顶面积不到 0.2%（灯泡、太阳、金属反光）本来就应该是纯白，不为它压暗整张照片；
///  3. 压暗：到顶面积超过 0.2% 就把曝光补偿往下压 1/6 档，超过 2% 压 1/3 档，超过 10%（大片白墙、床单）压 1/2 档；
///  4. 恢复：最亮的 0.5% 像素都明显低于顶（< 205/255）时，再慢慢往回加 1/6 档；
///     “压暗”和“恢复”的门槛之间留了缓冲区，加上每次调整后等两次测量，曝光不会来回跳；
///  5. 限幅：光线好时最多压 1.5 档；ISO ≥ 800 / 1600 / 3200 时最多 1 / 0.5 / 0.3 档，避免暗部噪点太多；
///     整体已经很暗（中间调很低，比如逆光人像）时不再压，保主体，窗外过曝就让它过曝。
///     这里的 ISO 是“不压暗时相机本来会用的 ISO”（调用方换算）：按压暗以后的 ISO 判断会越压越低、越压越狠。
///  6. 光源不管：压暗 1 档（或到上限）以后到顶面积几乎没变（还剩 75% 以上）= 灯、窗外强光这类光源，
///     怎么压都救不回来，只会让其他地方噪点变多 → 放回去，直到画面明显变化再重新判断。
///
/// 只改变拍摄时的曝光量，不做任何图像处理；成片亮度由自动亮度（AutoExposure）补回。
struct HighlightMeasurement {
    /// 到顶像素的比例（0…1）
    var clipped: Float
    /// 第 99.5 百分位的最大通道值（0…255，sRGB 编码）
    var p995: Float
    /// 中间调亮度（线性，0…1）
    var medianLinear: Float

    /// 接近白点但亮度尚未截断的区域（多通道亮，排除纯红汤汁等单通道饱和）。
    var brightSurface: Float = 0

    /// 从 8 位 sRGB 小图测量
    static func measure(rgba8 bytes: [UInt8]) -> HighlightMeasurement? {
        let n = bytes.count / 4
        guard n >= 64 else { return nil }
        var maxHist = [Int](repeating: 0, count: 256)
        var lumHist = [Int](repeating: 0, count: 256)
        var clipped = 0
        var bright = 0
        for i in 0..<n {
            let r = Int(bytes[4 * i]), g = Int(bytes[4 * i + 1]), b = Int(bytes[4 * i + 2])
            let m = max(r, max(g, b))
            maxHist[m] += 1
            if m >= 250 { clipped += 1 }
            let y = (2126 * r + 7152 * g + 722 * b) / 10_000
            if y >= 232 && y < 250 && min(r, g, b) >= 190 { bright += 1 }
            lumHist[min(255, y)] += 1
        }
        func percentile(_ hist: [Int], _ p: Float) -> Int {
            let target = Int(Float(n) * p)
            var acc = 0
            for v in 0..<256 {
                acc += hist[v]
                if acc > target { return v }
            }
            return 255
        }
        let p995 = Float(percentile(maxHist, 0.995))
        let median = ColorMath.srgbToLinear(Float(percentile(lumHist, 0.5)) / 255)
        return HighlightMeasurement(clipped: Float(clipped) / Float(n), p995: p995, medianLinear: median,
                                    brightSurface: Float(bright) / Float(n))
    }
}

final class HighlightGuard {
    /// 当前额外的曝光补偿（EV，≤ 0）
    private(set) var bias: Float = 0
    private var cooldown = 0
    /// 开始压暗时的到顶面积
    private var clipAtStart: Float?
    /// 判断为光源（压暗没用）时的到顶面积；nil = 不是
    private var lightSourceClip: Float?

    func reset() {
        bias = 0
        cooldown = 0
        clipAtStart = nil
        lightSourceClip = nil
    }

    /// 输入一次测量和“不压暗时相机本来会用的 ISO”，返回新的额外曝光补偿
    func update(_ m: HighlightMeasurement, iso: Float) -> Float {
        let floor: Float = iso >= 3200 ? -0.3 : (iso >= 1600 ? -0.5 : (iso >= 800 ? -1.0 : -1.5))
        if bias < floor { bias = floor }          // 光线变暗、ISO 升高时，放回一部分
        if cooldown > 0 {
            cooldown -= 1
            return bias
        }
        // 深色主体旁的亮桌面、白色食物往往先丢层次，不能等最大通道到顶后才响应。
        // 只在亮暗反差明显时提前留出至多半档。雪地、极暗夜景、零星灯泡不触发。
        let mixed = m.brightSurface >= 0.045 && m.medianLinear > 0.012 && m.medianLinear < 0.45
        let reserve = max(floor, m.brightSurface >= 0.10 ? -0.5 : -1.0 / 3.0)
        if let ls = lightSourceClip {
            // 光源：画面明显变化（到顶面积变化超过一半）才重新判断；在那之前慢慢放回去
            if abs(m.clipped - ls) > max(0.5 * ls, 0.005) {
                lightSourceClip = nil
                clipAtStart = nil
            } else {
                // 灯本身不可恢复，旁边有大面积可恢复的亮表面时仍给它保留余量。
                let target: Float = mixed ? reserve : 0
                if bias < target {
                    bias = min(bias + 1.0 / 6.0, target)
                    cooldown = 2
                } else if bias > target {
                    bias = target
                    cooldown = 2
                }
                return bias
            }
        }
        if bias >= 0 { clipAtStart = nil }
        if m.clipped > 0.002, let start = clipAtStart, bias <= max(-1.0, floor) + 0.01,
           m.clipped > 0.75 * start {
            // 已经压了 1 档（或到上限），到顶的地方几乎没少：是光源，压暗没用，下次开始放回去
            lightSourceClip = m.clipped
            return bias
        }
        if mixed && bias > reserve && (m.clipped <= 0.002 || m.medianLinear <= 0.03) {
            bias = reserve
            cooldown = 2
        } else if m.clipped > 0.002 && m.medianLinear > 0.03 && bias > floor {
            if clipAtStart == nil { clipAtStart = m.clipped }
            let step: Float = m.clipped > 0.10 ? 0.5 : (m.clipped > 0.02 ? 1.0 / 3.0 : 1.0 / 6.0)
            bias = max(min(bias - step, mixed ? reserve : 0), floor)
            cooldown = 2
        } else if m.p995 < 205 && bias < 0 {
            bias = min(bias + 1.0 / 6.0, 0)
            cooldown = 2
        }
        return bias
    }
}
