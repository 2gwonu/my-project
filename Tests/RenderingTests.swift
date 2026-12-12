import CoreImage
import XCTest
@testable import ZeroSharpCamera

final class RenderingTests: XCTestCase {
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
            arguments: [solid(SIMD3(repeating: 0.18)), Float(1), Float(1.4), Float(42), CIVector(x: 0, y: 0)]))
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
