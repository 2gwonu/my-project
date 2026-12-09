import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 风格抽屉的“样张”：用户从相册选一张照片，所有风格都在它上面渲染，方便直观对比。
/// 照片缩小到长边 1000 像素存在 App 自己的目录里；按取景框同样的参考曲线反推成近似场景数据，
/// 再走和成片完全同一条处理链（所以样张上看到的就是这个风格的效果，只是来源是一张已经出好的照片，属于近似）。
enum StyleReference {
    struct Sources {
        /// 卡片用（长边 240）
        let small: CIImage
        /// 大预览用（长边 720）
        let large: CIImage
        let frame: FrameParameters
    }

    static var url: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("StyleReference.jpg")
    }

    static var exists: Bool { FileManager.default.fileExists(atPath: url.path) }

    enum Failure: Error { case unreadable }

    static func save(_ data: Data) throws {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,   // 按拍摄方向转正
            kCGImageSourceThumbnailMaxPixelSize: 1000
        ]
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw Failure.unreadable }
        CGImageDestinationAddImage(dest, cg, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw Failure.unreadable }
    }

    static func loadSources(context: CIContext) -> Sources? {
        guard exists, let img = CIImage(contentsOf: url) else { return nil }

        func scene(_ maxSide: CGFloat) -> (image: CIImage, values: [Float], width: Int, height: Int)? {
            let d = Readback.downscaled(img, maxSide: maxSide)
            let unrendered = ImagePipeline.unrenderDisplay(d.image)
            guard let s = Readback.rgbaFloat(unrendered, maxSide: maxSide, context: context) else { return nil }
            let data = s.values.withUnsafeBufferPointer { Data(buffer: $0) }
            let ci = CIImage(bitmapData: data, bytesPerRow: s.width * 16,
                             size: CGSize(width: s.width, height: s.height),
                             format: .RGBAf, colorSpace: ColorSpaces.linearP3)
            return (ci, s.values, s.width, s.height)
        }
        guard let small = scene(240), let large = scene(720) else { return nil }
        // 亮度按 App 自己的自动亮度来（和拍这个场景时一致）
        let ev = AutoExposure.compute(rgba: small.values, width: small.width, height: small.height,
                                      whiteLevel: ToneCurve.previewWhiteLevel,
                                      contrast: ToneCurve.baseContrast) ?? 0
        let frame = FrameParameters(autoEV: ev, biasEV: 0, whiteLevel: ToneCurve.previewWhiteLevel,
                                    outputGamut: .sRGB, grainEnabled: false, seed: 7, dither: false,
                                    calibration: nil, wbGains: SIMD3<Float>(1, 1, 1))
        return Sources(small: small.image, large: large.image, frame: frame)
    }
}
