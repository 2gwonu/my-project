import CoreImage
import ImageIO
import Metal
import UniformTypeIdentifiers

enum PhotoKernels {
    private static let library: Data? = {
        let bundled = Bundle.main.url(forResource: "default", withExtension: "metallib")
        #if os(macOS)
        let toolResource = URL(fileURLWithPath: CommandLine.arguments[0])
            .deletingLastPathComponent().appendingPathComponent("default.metallib")
        let path = bundled ?? toolResource
        return try? Data(contentsOf: path)
        #else
        return bundled.flatMap { try? Data(contentsOf: $0) }
        #endif
    }()
    static let shoulder = color("photoShoulder")
    static let lutShoulder = color("lutShoulder")
    static let opticalLight = color("opticalLight")
    static let finderCurve = color("finderCurve")
    static let grain = color("photoGrain")
    static let zebra = color("finderZebra")
    static let peaking = color("finderPeaks")

    private static func color(_ name: String) -> CIColorKernel? {
        guard let library else { return nil }
        return try? CIColorKernel(functionName: name, fromMetalLibraryData: library)
    }
}

enum ImageTone {
    case sceneLinear
    case displayReferred
}

final class Imaging {
    static let linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    static let display = CGColorSpace(name: CGColorSpace.sRGB)!
    let context: CIContext

    init(device: MTLDevice? = MTLCreateSystemDefaultDevice()) {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: Self.linear, .outputColorSpace: Self.display,
            .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false
        ]
        context = device.map { CIContext(mtlDevice: $0, options: options) } ?? CIContext(options: options)
    }

    func raw(_ data: Data, whiteBalance: WhiteBalance, adjustment: Float = 0, scale: Float = 1) throws -> CIImage {
        guard let decoder = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else {
            throw CameraError.decode
        }
        if scale < 1 { decoder.scaleFactor = scale }
        // Retain the decoder's DNG baseline, black level and profile. The internal
        // exposure offset buys decoder headroom and is inverted exactly once below.
        decoder.exposure = -1
        decoder.boostAmount = 0
        decoder.extendedDynamicRangeAmount = 0
        if decoder.isSharpnessSupported { decoder.sharpnessAmount = 0 }
        if decoder.isDetailSupported { decoder.detailAmount = 0 }
        if decoder.isContrastSupported { decoder.contrastAmount = 0 }
        if decoder.isLocalToneMapSupported { decoder.localToneMapAmount = 0 }
        if decoder.isLuminanceNoiseReductionSupported { decoder.luminanceNoiseReductionAmount = 0 }
        if decoder.isColorNoiseReductionSupported { decoder.colorNoiseReductionAmount = 0 }
        if decoder.isLensCorrectionSupported { decoder.isLensCorrectionEnabled = true }
        if case let .manual(temperature, tint) = whiteBalance {
            decoder.neutralTemperature = temperature
            decoder.neutralTint = tint
        }
        guard let source = decoder.outputImage else { throw CameraError.decode }
        return source.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 1 + adjustment])
    }

    func crop(_ source: CIImage, settings: RenderSettings) -> CIImage {
        let roi = settings.shape.rect(in: source.extent, zoom: settings.zoom)
        return source.cropped(to: roi).transformed(by: CGAffineTransform(translationX: -roi.minX, y: -roi.minY))
    }

    func render(_ frame: CIImage, look: Look, tone: ImageTone = .sceneLinear,
                skipGrain: Bool = false, seed: Float = 0) -> CIImage {
        let bounds = frame.extent
        let style = look.settings
        let strength = min(1, max(0, style.strength))
        var result = frame
        let scale = max(bounds.width, bounds.height) / 3000
        if strength > 0, style.bloom > 0 || style.halation > 0 || style.diffusion > 0,
           let light = PhotoKernels.opticalLight?.apply(extent: bounds, arguments: [frame]) {
            if style.diffusion > 0 {
                let soft = frame.clampedToExtent().applyingGaussianBlur(sigma: max(0.5, scale * 2.2))
                    .cropped(to: bounds)
                result = mix(result, soft, amount: style.diffusion * strength * 0.27)
            }
            if style.bloom > 0 {
                let glow = light.clampedToExtent().applyingGaussianBlur(sigma: max(1, scale * 14))
                result = add(glow, to: result, amount: style.bloom * strength, bounds: bounds)
            }
            if style.halation > 0 {
                let blurred = light.clampedToExtent().applyingGaussianBlur(sigma: max(1, scale * 7))
                    .cropped(to: bounds)
                let fringe = light.applyingFilter("CISubtractBlendMode", parameters: [kCIInputBackgroundImageKey: blurred])
                    .applyingFilter("CIColorMatrix", parameters: [
                        "inputGVector": CIVector(x: 0, y: 0.15, z: 0, w: 0),
                        "inputBVector": CIVector(x: 0, y: 0, z: 0.035, w: 0)
                    ])
                result = add(fringe, to: result, amount: style.halation * strength, bounds: bounds)
            }
        }
        // SDR video and processed photos already carry an output tone curve.
        if tone == .sceneLinear {
            result = PhotoKernels.shoulder?.apply(extent: bounds, arguments: [result]) ?? result
        }
        if let cube = look.cube, strength > 0 {
            let range = cube.maximum - cube.minimum
            let lutInput: CIImage
            if let ceiling = cube.highlightCeiling {
                lutInput = PhotoKernels.lutShoulder?.apply(extent: bounds, arguments: [result, ceiling]) ?? result
            } else {
                lutInput = result
            }
            let encoded = lutInput.applyingFilter("CILinearToSRGBToneCurve")
            let normalized = encoded.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: CGFloat(1 / range.x), y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: CGFloat(1 / range.y), z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: CGFloat(1 / range.z), w: 0),
                "inputBiasVector": CIVector(x: CGFloat(-cube.minimum.x / range.x),
                                           y: CGFloat(-cube.minimum.y / range.y),
                                           z: CGFloat(-cube.minimum.z / range.z), w: 0)
            ])
            let mapped = normalized.applyingFilter("CIColorCube", parameters: [
                "inputCubeDimension": cube.dimension, "inputCubeData": cube.values
            ]).applyingFilter("CISRGBToneCurveToLinear")
            result = mix(result, mapped, amount: strength)
        }
        if style.grain > 0, strength > 0, !skipGrain,
           let textured = PhotoKernels.grain?.apply(extent: bounds, arguments: [
                result, style.grain * strength * 0.11, max(1, scale * 1.6), seed
           ]) {
            result = textured
        }
        return result.cropped(to: bounds)
    }

    private func mix(_ source: CIImage, _ target: CIImage, amount: Double) -> CIImage {
        source.applyingFilter("CIDissolveTransition", parameters: [
            kCIInputTargetImageKey: target, kCIInputTimeKey: min(1, max(0, amount))
        ])
    }

    private func add(_ light: CIImage, to image: CIImage, amount: Double, bounds: CGRect) -> CIImage {
        light.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: log2(amount)])
            .cropped(to: bounds)
            .applyingFilter("CIAdditionCompositing", parameters: [kCIInputBackgroundImageKey: image])
    }

    func sample(_ image: CIImage, protectionEV: Float) -> (bright: Float, clipping: Float, middle: Float, observedClipping: Float, observedBright: Float, bins: [Float]) {
        let size = 48
        let thumbnail = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(size) / image.extent.width, y: CGFloat(size) / image.extent.height))
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        pixels.withUnsafeMutableBytes {
            guard let address = $0.baseAddress else { return }
            context.render(thumbnail, toBitmap: address, rowBytes: size * 4,
                           bounds: CGRect(x: 0, y: 0, width: size, height: size),
                           format: .RGBA8, colorSpace: Self.display)
        }
        // Use thresholds in the estimated exposure before our own protection bias.
        // Preserve stability when feedback has already reduced the device exposure.
        func threshold(_ code: Double) -> Int {
            let value = code / 255
            let linear = pow((value + 0.055) / 1.055, 2.4) * exp2(-Double(protectionEV))
            return Int((255 * (1.055 * pow(linear, 1 / 2.4) - 0.055)).rounded())
        }
        let middleCode = threshold(145)
        let brightCode = threshold(224)
        let clippingLuma = threshold(212)
        let clippingChannel = threshold(250)
        var bright: Float = 0
        var clipping: Float = 0
        var middle: Float = 0
        var observedClipping: Float = 0
        var observedBright: Float = 0
        var bins = [Float](repeating: 0, count: 32)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            let gray = (54 * r + 183 * g + 19 * b) >> 8
            if gray >= middleCode { middle += 1 }
            if gray >= brightCode { bright += 1 }
            let peak = max(r, max(g, b))
            if gray >= clippingLuma && peak >= clippingChannel { clipping += 1 }
            if gray >= 212 && peak >= 250 { observedClipping += 1 }
            if gray >= 212 { observedBright += 1 }
            bins[gray >> 3] += 1
        }
        let peak = bins.max() ?? 1
        let count = Float(size * size)
        return (bright / count, clipping / count, middle / count, observedClipping / count, observedBright / count,
                bins.map { sqrt($0 / max(1, peak)) })
    }

    /// 套用取景对齐成片的亮度曲线（取景用）。
    func calibrated(_ frame: CIImage, curve: FinderCurve?) -> CIImage {
        guard let curve, curve.count > 0, let kernel = PhotoKernels.finderCurve else { return frame }
        let k = curve.knots.map { CGFloat($0) }
        return kernel.apply(extent: frame.extent, arguments: [
            frame, CIVector(x: k[0], y: k[1], z: k[2], w: k[3]), CIVector(x: k[4], y: k[5], z: k[6], w: k[7]),
            CIVector(x: k[8], y: k[9], z: k[10], w: k[11]), CIVector(x: k[12], y: k[13], z: k[14], w: k[15]), k[16]
        ]) ?? frame
    }

    /// 缩小后的编码亮度分位数（`FinderCurve.quantiles`），取景帧和成片用同一种算法。
    func lumaQuantiles(_ image: CIImage) -> [Float] {
        let size = 64
        guard image.extent.width > 0, image.extent.height > 0 else { return [] }
        let thumbnail = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(size) / image.extent.width,
                                               y: CGFloat(size) / image.extent.height))
        var pixels = [Float](repeating: 0, count: size * size * 4)
        pixels.withUnsafeMutableBytes {
            guard let address = $0.baseAddress else { return }
            context.render(thumbnail, toBitmap: address, rowBytes: size * 16,
                           bounds: CGRect(x: 0, y: 0, width: size, height: size),
                           format: .RGBAf, colorSpace: Self.linear)
        }
        var luma = [Float]()
        luma.reserveCapacity(size * size)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let y = max(0, 0.2126 * pixels[i] + 0.7152 * pixels[i + 1] + 0.0722 * pixels[i + 2])
            let v = min(y, 1)
            luma.append(v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055)
        }
        luma.sort()
        return FinderCurve.quantiles.map { luma[min(luma.count - 1, Int($0 * Float(luma.count)))] }
    }

    /// 成片未套滤镜时的亮度分位数（小尺寸解码，用于取景校准）。
    func developedQuantiles(_ dng: Data, settings: RenderSettings) throws -> [Float] {
        let source = try raw(dng, whiteBalance: settings.whiteBalance, adjustment: settings.developmentEV, scale: 0.125)
        return lumaQuantiles(render(crop(source, settings: settings), look: Look()))
    }

    func developed(_ dng: Data, settings: RenderSettings, seed: Float) throws -> CIImage {
        let source = try raw(dng, whiteBalance: settings.whiteBalance, adjustment: settings.developmentEV)
        return render(crop(source, settings: settings), look: settings.look, seed: seed)
    }

    func encode(_ image: CIImage, metadata: [String: Any], settings: RenderSettings) throws -> Data {
        guard let bitmap = context.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: Self.display) else {
            throw CameraError.encode
        }
        let type = settings.jpeg ? UTType.jpeg : UTType.heic
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
            throw CameraError.encode
        }
        var properties: [String: Any] = [
            kCGImageDestinationLossyCompressionQuality as String: settings.quality,
            kCGImagePropertyOrientation as String: 1
        ]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] {
            if let group = metadata[key as String] as? [String: Any] {
                properties[key as String] = group.filter {
                    ![kCGImagePropertyOrientation as String, kCGImagePropertyExifPixelXDimension as String,
                      kCGImagePropertyExifPixelYDimension as String].contains($0.key)
                }
            }
        }
        CGImageDestinationAddImage(destination, bitmap, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CameraError.encode }
        return data as Data
    }
}
