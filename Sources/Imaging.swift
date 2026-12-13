import CoreImage
import ImageIO
import Metal
import UniformTypeIdentifiers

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

    // Scale all positive channels together to keep the hue through the shoulder.
    private static let shoulder = CIColorKernel(source: """
        kernel vec4 shoulder(__sample image) {
            vec3 rgb = max(image.rgb, vec3(0.0));
            float m = max(rgb.r, max(rgb.g, rgb.b));
            float x = max(0.0, m - 0.64);
            float y = 0.64 + 0.36 * x / (0.36 + x);
            return vec4(rgb * (m > 0.64 ? y / m : 1.0), image.a);
        }
        """)

    private static let highlights = CIColorKernel(source: """
        kernel vec4 highlights(__sample image) {
            float y = dot(max(image.rgb, vec3(0.0)), vec3(0.2126, 0.7152, 0.0722));
            return vec4(image.rgb * (smoothstep(0.48, 1.0, y) * 0.4), 1.0);
        }
        """)

    private static let grain = CIColorKernel(source: """
        kernel vec4 grain(__sample image, float amount, float scale, float seed) {
            vec2 cell = floor(destCoord() / scale);
            vec2 key = mod(cell, 127.0) + mod(floor(cell / 127.0), 127.0) * 1.613 + seed;
            float a = fract(sin(dot(key, vec2(12.9898, 78.233))) * 43758.5453);
            float b = fract(sin(dot(key, vec2(39.3467, 11.135))) * 27463.4911);
            float y = dot(max(image.rgb, vec3(0.0)), vec3(0.2126, 0.7152, 0.0722));
            float response = sqrt(min(1.0, y)) * (1.0 - smoothstep(0.40, 1.0, y));
            return vec4(max(vec3(0.0), image.rgb + (a + b - 1.0) * amount * response), image.a);
        }
        """)

    func raw(_ data: Data, whiteBalance: WhiteBalance, adjustment: Float = 0) throws -> CIImage {
        guard let decoder = CIRAWFilter(imageData: data, identifierHint: "com.adobe.raw-image") else {
            throw CameraError.decode
        }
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

    func render(_ frame: CIImage, look: Look, preview: Bool = false, seed: Float = 0) -> CIImage {
        let bounds = frame.extent
        let style = look.settings
        let strength = min(1, max(0, style.strength))
        var result = frame
        let scale = max(bounds.width, bounds.height) / 3000
        if strength > 0, style.bloom > 0 || style.halation > 0 || style.diffusion > 0,
           let light = Self.highlights?.apply(extent: bounds, arguments: [frame]) {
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
        result = Self.shoulder?.apply(extent: bounds, arguments: [result]) ?? result
        if let cube = look.cube, strength > 0 {
            let range = cube.maximum - cube.minimum
            let encoded = result.applyingFilter("CILinearToSRGBToneCurve")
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
        if style.grain > 0, strength > 0, !preview,
           let textured = Self.grain?.apply(extent: bounds, arguments: [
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

    func sample(_ image: CIImage, protectionEV: Float) -> (bright: Float, clipping: Float, bins: [Float]) {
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
        let brightCode = threshold(224)
        let clippingLuma = threshold(212)
        let clippingChannel = threshold(250)
        var bright: Float = 0
        var clipping: Float = 0
        var bins = [Float](repeating: 0, count: 32)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Int(pixels[i]), g = Int(pixels[i + 1]), b = Int(pixels[i + 2])
            let gray = (54 * r + 183 * g + 19 * b) >> 8
            if gray >= brightCode { bright += 1 }
            if gray >= clippingLuma && max(r, max(g, b)) >= clippingChannel { clipping += 1 }
            bins[gray >> 3] += 1
        }
        let peak = bins.max() ?? 1
        return (bright / Float(size * size), clipping / Float(size * size),
                bins.map { sqrt($0 / max(1, peak)) })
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
