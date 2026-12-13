import CoreGraphics
import CoreImage
import Metal
import CoreVideo

/// 全 App 共用的色彩空间与 GPU 资源。
enum ColorSpaces {
    /// 工作色彩空间：线性 Display P3（extended，允许 <0 和 >1 的值）
    static let linearP3: CGColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    static let sRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let displayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
}

enum GPU {
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()

    /// 大图和光学中间层共用半浮点、线性 P3 格式。IOSurface 可直接作为后续 Metal 输入，
    /// 避免先读回 Swift Data 再上传。CIImage 持有缓冲区，不能在它仍被引用时重写。
    static func materialize(_ image: CIImage, context: CIContext) -> CIImage {
        let r = image.extent
        guard !r.isInfinite, !r.isEmpty else { return image }
        let w = Int(ceil(r.width)), h = Int(ceil(r.height))
        // CVPixelBuffer 的写入区域以缓冲区原点为准。先平移源图，避免非零原点时裁掉边缘。
        let bounds = CGRect(x: 0, y: 0, width: CGFloat(w), height: CGFloat(h))
        let aligned = image.transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY))
        let shift = CGAffineTransform(translationX: r.minX, y: r.minY)
        if device != nil {
            var buffer: CVPixelBuffer?
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
            let status = CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_64RGBAHalf,
                                             attrs as CFDictionary, &buffer)
            if status == kCVReturnSuccess, let buffer {
                context.render(aligned, to: buffer, bounds: bounds, colorSpace: ColorSpaces.linearP3)
                return CIImage(cvPixelBuffer: buffer, options: [.colorSpace: ColorSpaces.linearP3])
                    .transformed(by: shift)
            }
        }
        // 无 Metal 或缓冲区分配失败时仍保留扩展动态范围。
        let rowBytes = w * 8
        var data = Data(count: rowBytes * h)
        data.withUnsafeMutableBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            context.render(aligned, toBitmap: base, rowBytes: rowBytes, bounds: bounds,
                           format: .RGBAh, colorSpace: ColorSpaces.linearP3)
        }
        return CIImage(bitmapData: data, bytesPerRow: rowBytes, size: CGSize(width: w, height: h),
                       format: .RGBAh, colorSpace: ColorSpaces.linearP3).transformed(by: shift)
    }

    /// 统一的高精度 CIContext 配置：半浮点（RGBAh）+ 线性 Display P3 工作空间。
    static func makeContext(cacheIntermediates: Bool = false) -> CIContext {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: ColorSpaces.linearP3,
            .workingFormat: NSNumber(value: CIFormat.RGBAh.rawValue),
            .cacheIntermediates: NSNumber(value: cacheIntermediates),
            .useSoftwareRenderer: NSNumber(value: false)
        ]
        if let device {
            return CIContext(mtlDevice: device, options: options)
        }
        return CIContext(options: options)
    }
}

enum ColorMath {
    static let lumaP3 = SIMD3<Float>(0.2289746, 0.6917385, 0.0792869)
    static let luma709 = SIMD3<Float>(0.2126390, 0.7151687, 0.0721923)

    static func srgbToLinear(_ v: Float) -> Float {
        v <= 0.04045 ? v / 12.92 : powf((v + 0.055) / 1.055, 2.4)
    }

    static func linearToSRGB(_ v: Float) -> Float {
        v <= 0.0031308 ? v * 12.92 : 1.055 * powf(v, 1 / 2.4) - 0.055
    }

    static func dot3(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        a.x * b.x + a.y * b.y + a.z * b.z
    }

    static func mix3(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ t: Float) -> SIMD3<Float> {
        a + (b - a) * t
    }

    static func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
        let t = min(max((x - e0) / (e1 - e0), 0), 1)
        return t * t * (3 - 2 * t)
    }

    static func clamp01(_ v: Float) -> Float { min(max(v, 0), 1) }

    static func srgbToLinear3(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(srgbToLinear(v.x), srgbToLinear(v.y), srgbToLinear(v.z))
    }

    static func linearToSRGB3(_ v: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>(linearToSRGB(max(v.x, 0)), linearToSRGB(max(v.y, 0)), linearToSRGB(max(v.z, 0)))
    }

    /// 线性 Display P3 → 线性 sRGB（与 ZeroKernels.metal 的 zs::p3ToSRGB 一致）
    static func p3ToSRGB(_ c: SIMD3<Float>) -> SIMD3<Float> {
        SIMD3<Float>( 1.2249402 * c.x - 0.2249402 * c.y,
                     -0.0420570 * c.x + 1.0420570 * c.y,
                     -0.0196376 * c.x - 0.0786360 * c.y + 1.0982736 * c.z)
    }

    /// 与 zs::compressChroma 一致：保持亮度和色相，只沿色度方向平滑收进 [0,1]³
    static func compressChroma(Y: Float, d: SIMD3<Float>, knee: Float) -> SIMD3<Float> {
        var x: Float = 0
        for i in 0..<3 {
            let di = d[i]
            if di > 1e-7 { x = max(x, di / max(1 - Y, 1e-6)) }
            else if di < -1e-7 { x = max(x, -di / max(Y, 1e-6)) }
        }
        if x <= knee { return SIMD3<Float>(repeating: Y) + d }
        let r = 1 - knee
        let xc = knee + r * tanhf((x - knee) / r)
        return SIMD3<Float>(repeating: Y) + d * (xc / x)
    }
}
