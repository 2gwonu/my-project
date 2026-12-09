import CoreImage
import Foundation

/// 把 CIImage 缩小后读回 CPU，用于直方图、自动亮度和取景框校准。
enum Readback {
    static func downscaled(_ image: CIImage, maxSide: CGFloat) -> (image: CIImage, width: Int, height: Int) {
        let e = image.extent
        let s = min(1, maxSide / max(e.width, e.height, 1))
        let w = max(1, Int((e.width * s).rounded(.down)))
        let h = max(1, Int((e.height * s).rounded(.down)))
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
        return (image.transformed(by: t, highQualityDownsample: true), w, h)
    }

    /// 8 位 RGBA（指定输出色彩空间，通常是 sRGB）
    static func rgba8(_ image: CIImage, maxSide: CGFloat, context: CIContext,
                      colorSpace: CGColorSpace) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard !image.extent.isInfinite, !image.extent.isEmpty else { return nil }
        let d = downscaled(image, maxSide: maxSide)
        var buffer = [UInt8](repeating: 0, count: d.width * d.height * 4)
        context.render(d.image, toBitmap: &buffer, rowBytes: d.width * 4,
                       bounds: CGRect(x: 0, y: 0, width: d.width, height: d.height),
                       format: .RGBA8, colorSpace: colorSpace)
        return (buffer, d.width, d.height)
    }

    /// 32 位浮点 RGBA，线性 Display P3（extended，不截断）
    static func rgbaFloat(_ image: CIImage, maxSide: CGFloat,
                          context: CIContext) -> (values: [Float], width: Int, height: Int)? {
        guard !image.extent.isInfinite, !image.extent.isEmpty else { return nil }
        let d = downscaled(image, maxSide: maxSide)
        var buffer = [Float](repeating: 0, count: d.width * d.height * 4)
        context.render(d.image, toBitmap: &buffer, rowBytes: d.width * 16,
                       bounds: CGRect(x: 0, y: 0, width: d.width, height: d.height),
                       format: .RGBAf, colorSpace: ColorSpaces.linearP3)
        return (buffer, d.width, d.height)
    }
}

/// 亮度直方图（256 档，sRGB 编码亮度）+ 平均色彩
struct ImageStats: Codable, Equatable {
    var histogram: [Float]
    var mean: [Float]
    /// 按颜色校准用：统计小图本身（8 位 sRGB RGBA，长边约 240 像素）。配对时先对齐再切小格（见 PreviewColorModel）
    var pixels: [UInt8]? = nil
    var width: Int? = nil
    var height: Int? = nil

    /// width / height：小图尺寸（给了才保留小图）
    static func compute(rgba8 bytes: [UInt8], width: Int, height: Int) -> ImageStats {
        var stats = compute(rgba8: bytes)
        guard width > 0, height > 0, width * height * 4 == bytes.count else { return stats }
        stats.pixels = bytes
        stats.width = width
        stats.height = height
        return stats
    }

    static func compute(rgba8 bytes: [UInt8]) -> ImageStats {
        var hist = [Float](repeating: 0, count: 256)
        var sr: Double = 0, sg: Double = 0, sb: Double = 0
        let n = bytes.count / 4
        guard n > 0 else { return ImageStats(histogram: hist, mean: [0, 0, 0]) }
        for i in 0..<n {
            let r = Float(bytes[4 * i]), g = Float(bytes[4 * i + 1]), b = Float(bytes[4 * i + 2])
            let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
            hist[min(255, max(0, Int(y + 0.5)))] += 1
            sr += Double(r); sg += Double(g); sb += Double(b)
        }
        let inv = 1 / Float(n)
        for i in 0..<256 { hist[i] *= inv }
        let m = 1 / (Double(n) * 255)
        return ImageStats(histogram: hist, mean: [Float(sr * m), Float(sg * m), Float(sb * m)])
    }

    /// 分位数（返回 0…1 的 sRGB 编码亮度）
    func quantile(_ q: Float) -> Float {
        var cumulative: Float = 0
        for i in 0..<histogram.count {
            let next = cumulative + histogram[i]
            if next >= q {
                let frac = histogram[i] > 0 ? (q - cumulative) / histogram[i] : 0
                return min(max((Float(i) - 0.5 + frac) / 255, 0), 1)
            }
            cumulative = next
        }
        return 1
    }

    /// 给界面显示用：合并成较少的档位，并做平方根压缩，最高值 = 1
    func displayBins(_ count: Int) -> [Float] {
        guard count > 0, histogram.count >= count else { return [] }
        let per = histogram.count / count
        var out = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var s: Float = 0
            for j in 0..<per { s += histogram[i * per + j] }
            out[i] = sqrtf(s)
        }
        let mx = out.max() ?? 1
        return mx > 0 ? out.map { $0 / mx } : out
    }
}
