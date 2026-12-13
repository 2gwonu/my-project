import CoreImage
import simd
import XCTest
@testable import ZeroSharpCamera

final class RenderingTests: XCTestCase {
    func testMidtoneLiftPreservesDeepShadowsAndHighlights() throws {
        let kernel = try XCTUnwrap(KernelLibrary.kernels?.liftMidtones)
        let context = GPU.makeContext()
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        func render(_ rgb: SIMD3<Float>, toSRGB: Float = 0) throws -> SIMD3<Float> {
            let output = try XCTUnwrap(kernel.apply(extent: bounds, arguments: [solid(rgb), toSRGB]))
            let pixel = try XCTUnwrap(Readback.rgbaFloat(output, maxSide: 8, context: context)).values
            return SIMD3(pixel[0], pixel[1], pixel[2])
        }
        for level: Float in [0, 0.009, 0.72, 0.9, 1] {
            XCTAssertEqual(try render(SIMD3(repeating: level)).x, level, accuracy: 0.0005)
        }
        XCTAssertEqual(try render(SIMD3(repeating: 0.18)).x, 0.225, accuracy: 0.001)
        let color = SIMD3<Float>(0.37, 0.12, 0.06)
        let lifted = try render(color)
        XCTAssertGreaterThan(lifted.y, color.y)
        XCTAssertEqual(lifted.x / lifted.y, color.x / color.y, accuracy: 0.003)
        let saturated = SIMD3<Float>(0.78, 0.12, 0.1)
        let mapped = ColorMath.p3ToSRGB(try render(saturated, toSRGB: 1))
        XCTAssertLessThanOrEqual(mapped.max(), 1.001)
    }

    func testMixedLightNeutralConfidence() {
        func estimate(coolCount: Int) -> AutoWhiteBalance.Estimate {
            var pixels = [Float]()
            for index in 0..<100 {
                let r: Float = index < coolCount ? 0.18 : 0.22
                pixels += [r, 0.20, 0.40 - r, 1]
            }
            return AutoWhiteBalance.estimate(rgba: pixels, whiteLevel: 1, strength: 0.7, sceneKelvin: 3100)
        }
        let single = estimate(coolCount: 0)
        let mixed = estimate(coolCount: 35)
        XCTAssertEqual(single.confidence, 1, accuracy: 0.01)
        XCTAssertLessThan(single.deltaTemperature, -0.10)
        XCTAssertLessThan(mixed.confidence, 0.40)
        XCTAssertLessThan(abs(mixed.deltaTemperature), abs(single.deltaTemperature) / 2)
    }

    func testLinearBufferKeepsExtendedRangeAndOrientation() throws {
        let context = GPU.makeContext()
        let patch = solid(SIMD3(1.75, 0.5, -0.125)).cropped(to: CGRect(x: 18, y: 24, width: 40, height: 38))
        let src = patch.composited(over: solid(SIMD3(repeating: 0.12)))
            .transformed(by: CGAffineTransform(translationX: 36, y: -8))
        let stored = GPU.materialize(src, context: context)
        XCTAssertEqual(src.extent, stored.extent)
        let a = try XCTUnwrap(Readback.rgbaFloat(src, maxSide: 256, context: context)).values
        let b = try XCTUnwrap(Readback.rgbaFloat(stored, maxSide: 256, context: context)).values
        XCTAssertEqual(a.count, b.count)
        XCTAssertGreaterThan(b.max() ?? 0, 1.7)
        XCTAssertLessThan(b.min() ?? 0, -0.12)
        XCTAssertLessThan(zip(a, b).map { abs($0.0 - $0.1) }.max() ?? 1, 0.002)
    }

    func testMicrocontrastProtectsHardEdges() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let context = GPU.makeContext()
        let base = solid(SIMD3(repeating: 0.18))
        func center(_ level: Float, softness: CGFloat) throws -> Float {
            let line = solid(SIMD3(repeating: level)).cropped(to: CGRect(x: 128, y: 0, width: 1, height: 256))
            let image = line.composited(over: base)
            let out = try XCTUnwrap(k.grade.apply(extent: extent, roiCallback: { _, r in
                r.insetBy(dx: -3, dy: -3)
            }, arguments: [image, CIVector(x: 1, y: 1, z: 1), Float(1), CIVector(x: 128, y: 128),
                Float(1.0 / 181.0), Float(0), Float(1), CIVector(x: 1, y: 0, z: 0),
                CIVector(x: 0, y: 1, z: 0), CIVector(x: 0, y: 0, z: 1),
                CIVector(x: 1, y: 2, z: softness)]))
            let pixels = try XCTUnwrap(Readback.rgbaFloat(out, maxSide: 256, context: context)).values
            return pixels[4 * (128 * 256 + 128)]
        }
        XCTAssertEqual(try center(0.18, softness: 0.2), 0.18, accuracy: 0.001)
        XCTAssertLessThan(try center(0.21, softness: 0.2), try center(0.21, softness: 0))
        XCTAssertEqual(try center(1, softness: 0.2), 1, accuracy: 0.002)
    }

    func testFilmOpticsOnLampAndFlatField() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let pipe = ImagePipeline()
        let context = GPU.makeContext()
        let field = solid(SIMD3(repeating: 0.02))
        let lamp = solid(SIMD3(repeating: 1))
            .cropped(to: CGRect(x: 124, y: 124, width: 8, height: 8)).composited(over: field)
        func render(_ src: CIImage, _ bloom: Float, _ halo: Float) throws -> [Float] {
            let out = pipe.applyFilmOptics(src, kernels: k, clipLevel: 1,
                                           bloom: bloom, halation: halo, extent: extent)
            return try XCTUnwrap(Readback.rgbaFloat(out, maxSide: 256, context: context)).values
        }
        let center = (128 * 256 + 128) * 4
        let edge = center + 4 * 4
        let flat = try render(field, 1, 1)
        XCTAssertTrue(flat.allSatisfy { $0.isFinite })
        XCTAssertEqual(flat[center], 0.02, accuracy: 0.0002)
        let soft = try render(lamp, 0.5, 0)
        let warm = try render(lamp, 0, 0.5)
        let both = try render(lamp, 0.5, 0.5)
        XCTAssertGreaterThanOrEqual(both[center], 0.999)
        XCTAssertGreaterThan(soft[edge], 0.02)
        XCTAssertEqual(soft[edge], soft[edge+2], accuracy: 0.001)
        XCTAssertGreaterThan(warm[edge], warm[edge+1])
        XCTAssertGreaterThan(warm[edge+1], warm[edge+2])
        XCTAssertEqual(warm[edge+2], 0.02, accuracy: 0.0002)
        XCTAssertGreaterThan(warm[edge], warm[edge + 32])
        XCTAssertEqual(both[edge], soft[edge] + warm[edge] - 0.02, accuracy: 0.002)
    }

    func testHalationDoesNotOutlineEqualLuminanceColors() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let base = solid(SIMD3(repeating: 0.18))
        let red = solid(SIMD3(0.18 / 0.2289746, 0, 0))
        let out = try XCTUnwrap(k.filmScatter.apply(extent: extent, arguments: [
            base, base, base, red, Float(1), Float(0), CIVector(x: 0.14, y: 0.035, z: 0)
        ]))
        let p = try XCTUnwrap(Readback.rgbaFloat(out, maxSide: 256, context: GPU.makeContext())).values
        XCTAssertEqual(p[0], 0.18, accuracy: 0.0005)
        XCTAssertEqual(p[1], p[0], accuracy: 0.0005)
    }

    func testFilmProfileAndLegacySettings() throws {
        var a = try JSONDecoder().decode(StyleAdjustments.self, from: Data("{}".utf8))
        XCTAssertEqual(a.filmTexture, 0.65)
        XCTAssertEqual(LookParameters.profile(.original, a, native: true), .zero)
        for category in [StyleCategory.negative, .slide, .blackWhite] {
            var style = FilmStyle(id: "test", name: "test", category: category, source: .none, defaults: a)
            style.native = NativeFilm(latitude: 3, pathToWhite: 0.4)
            let response = LookParameters.profile(style, a, native: true)
            XCTAssertEqual(response.x, 0.65)
            XCTAssertEqual(response.y, category == .blackWhite ? 0 : (category == .slide ? -0.65 : 0.65))
            XCTAssertEqual(LookParameters.profile(style, a, native: false), .zero)
            var off = a
            off.filmTexture = 0
            XCTAssertEqual(LookParameters.profile(style, off, native: true), .zero)
        }
        a.filmTexture = 0.38
        let data = try JSONEncoder().encode(a)
        XCTAssertEqual(try JSONDecoder().decode(StyleAdjustments.self, from: data), a)
    }

    func testWhiteSurfacesAcrossLightingConditions() {
        func exposure(_ ev100: Float, area: Float = 0.60, limit: Float = 8) -> Float {
            WhiteAnchor.lifted(ev: 0.5, evHi: limit,
                result: .init(fraction: area, level: 0.16), whiteLevel: 1,
                contrast: 1.25, frameEV100: ev100, normalEV: 0.5)
        }
        func code(_ ev: Float) -> Float {
            let gain = exp2f(ev)
            let y = ToneCurve(contrast: 1.25, white: gain).display(0.16 * gain)
            return 255 * ColorMath.linearToSRGB(y)
        }
        XCTAssertEqual(exposure(-1), 0.5)
        XCTAssertEqual(exposure(2.6, area: 0.10), 0.5)
        XCTAssertTrue((165...190).contains(code(exposure(2.6))))
        XCTAssertEqual(exposure(15, area: 0.25), 0.5)
        XCTAssertEqual(exposure(15, limit: 0.8), 0.8, accuracy: 0.001)
        for ev100 in stride(from: Float(12), through: 15, by: 0.25) {
            XCTAssertTrue((200...220).contains(code(exposure(ev100))))
        }
    }

    func testHighlightShoulder() {
        let curve = ToneCurve(contrast: 1.25, white: 4)
        XCTAssertEqual(curve.display(0.18), 0.18, accuracy: 0.00001)
        XCTAssertEqual(curve.display(4), 0.990, accuracy: 0.001)
        var previous: Float = 0
        for i in 1...1024 {
            let y = Float(i) / 256
            let v = curve.display(y)
            XCTAssertGreaterThan(v, previous)
            XCTAssertEqual(curve.scene(forDisplay: v), y, accuracy: 0.0002)
            previous = v
        }
    }

    private let extent = CGRect(x: 0, y: 0, width: 256, height: 256)

    private func solid(_ rgb: SIMD3<Float>) -> CIImage {
        let pixel = [rgb.x, rgb.y, rgb.z, Float(1)]
        let data = pixel.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: 16, size: CGSize(width: 1, height: 1),
                       format: .RGBAf, colorSpace: ColorSpaces.linearP3)
            .clampedToExtent().cropped(to: extent)
    }

    func testFilmWhiteFadePreservesCloudSeparation() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let context = GPU.makeContext()
        let gray = solid(SIMD3(repeating: 0.64))
        func output(_ level: Float, _ texture: Float, redScale: Float = 1, lut: CIImage? = nil, source: CIImage? = nil) throws -> Float {
            let scene = solid(SIMD3(level * redScale, level, level))
            let result = try XCTUnwrap(k.clipFade.apply(extent: extent, arguments: [
                lut ?? gray, scene, source ?? scene, Float(1), Float(1), Float(0.5),
                CIVector(x: 1, y: 0, z: 0), CIVector(x: 0, y: 1, z: 0),
                CIVector(x: 0, y: 0, z: 1), texture]))
            return try XCTUnwrap(Readback.rgbaFloat(result, maxSide: 256, context: context)).values[0]
        }
        let levels: [Float] = [0.5, 0.65, 0.75, 0.85, 0.95, 1]
        let values = try levels.map { try output($0, 0.65) }
        XCTAssertEqual(values[0], 0.64, accuracy: 0.002)
        XCTAssertEqual(values[5], 1, accuracy: 0.002)
        for i in 1..<values.count { XCTAssertGreaterThan(values[i], values[i - 1]) }
        let legacy = try output(0.75, 0)
        // γ2.2 空间中 0.64 和白色的中点，转回线性亮度。
        XCTAssertEqual(legacy, 0.809089, accuracy: 0.002)
        XCTAssertLessThan(values[2], legacy - 0.04)
        // 高彩度青色和灰色有相同的传感器峰值，青色要更快消色。
        let cyan = try output(0.75, 0.65, redScale: 0.25)
        XCTAssertGreaterThan(cyan, legacy)
        // LUT 输出已经全白时，仍能区分不同亮度的云层。
        let white = solid(SIMD3(repeating: 1))
        let lower = try output(0.82, 0.65, lut: white)
        let upper = try output(0.93, 0.65, lut: white)
        XCTAssertGreaterThan(upper - lower, 0.04)
        // 逐步升高 LUT 输出，进入高光压缩时不能跳暗。
        var last: Float = 0
        for step in 0...20 {
            let value = Float(60 + 2 * step) / 100
            let rendered = try output(0.5, 0.65, lut: solid(SIMD3(repeating: value)))
            XCTAssertGreaterThan(rendered, last)
            last = rendered
        }
        // 暗角把白点压低时，不得凭空产生灰色。
        XCTAssertEqual(try output(0.82, 0.65, lut: white, source: white), 1, accuracy: 0.002)
        XCTAssertEqual(try output(0.82, 0, lut: white), 1, accuracy: 0.002)
    }

    func testRedHighlightRolloffPreservesLuminance() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let context = GPU.makeContext()
        let red = solid(SIMD3(0.45, 0.04, 0.04))
        func render(_ input: SIMD3<Float>) throws -> SIMD3<Float> {
            let result = try XCTUnwrap(k.clipFade.apply(extent: extent, arguments: [
                solid(input), red, red, Float(1), Float(1), Float(0.5), CIVector(x: 1, y: 0, z: 0),
                CIVector(x: 0, y: 1, z: 0), CIVector(x: 0, y: 0, z: 1), Float(0.65)]))
            let p = try XCTUnwrap(Readback.rgbaFloat(result, maxSide: 256, context: context)).values
            return SIMD3(p[0], p[1], p[2])
        }
        let pink = SIMD3<Float>(0.98, 0.65, 0.72)
        let out = try render(pink)
        let weights = SIMD3<Float>(0.2289746, 0.6917385, 0.0792869)
        XCTAssertEqual(simd_dot(out, weights), simd_dot(pink, weights), accuracy: 0.002)
        XCTAssertLessThan(out.x - out.y, 0.31)
        let mid = SIMD3<Float>(0.42, 0.13, 0.15)
        XCTAssertLessThan(simd_length(try render(mid) - mid), 0.002)
    }

    func testBrightEdgeRetainsColorWithoutRaisingLuminance() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let gray = solid(SIMD3(repeating: 0.1))
        let red = solid(SIMD3(3, 0.1, 0.1))
        let out = try XCTUnwrap(k.chromaMerge.apply(extent: extent, arguments: [
            gray, red, Float(1), Float(1), LowLight.fadeLo, LowLight.fadeHi]))
        let p = try XCTUnwrap(Readback.rgbaFloat(out, maxSide: 256, context: GPU.makeContext())).values
        let y = p[0] * 0.2289746 + p[1] * 0.6917385 + p[2] * 0.0792869
        XCTAssertEqual(y, 0.1, accuracy: 0.001)
        XCTAssertLessThan(p[0] - p[1], 0.16)
    }

    func testGrainDoesNotLiftGrayOrTintIt() throws {
        let k = try XCTUnwrap(KernelLibrary.kernels)
        let out = try XCTUnwrap(k.grain.apply(extent: extent, roiCallback: { _, rect in rect },
            arguments: [solid(SIMD3(repeating: 0.18)), Float(1), Float(1.4), Float(42), CIVector(x: 0, y: 0), CIVector(x: 1, y: 0)]))
        let p = try XCTUnwrap(Readback.rgbaFloat(out, maxSide: 256, context: GPU.makeContext())).values
        var sum = 0.0, variance = 0.0
        var tint: Float = 0
        for i in stride(from: 0, to: p.count, by: 4) {
            sum += Double(p[i])
            variance += pow(Double(p[i]) - 0.18, 2)
            tint = max(tint, abs(p[i] - p[i+1]), abs(p[i] - p[i+2]))
        }
        XCTAssertLessThan(tint, 0.001)
        XCTAssertGreaterThan(variance / Double(p.count / 4), 0.0001)
        XCTAssertEqual(sum / Double(p.count / 4), 0.18, accuracy: 0.0015)
    }
}
