import CoreGraphics
import CoreImage
import Metal

/// 全 App 共用的色彩空间与 GPU 资源。
enum ColorSpaces {
    /// 工作色彩空间：线性 Display P3（extended，允许 <0 和 >1 的值）
    static let linearP3: CGColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    static let sRGB: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    static let displayP3: CGColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
}

enum GPU {
    static let device: MTLDevice? = MTLCreateSystemDefaultDevice()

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
}
