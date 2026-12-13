import CoreImage
import XCTest
@testable import ZeroSharpCamera

final class ImagingTests: XCTestCase {
    func testBundledCubeFilesDecode() throws {
        let entries = LUTLibrary().bundled
        XCTAssertEqual(entries.count, 17)
        for entry in entries {
            let url = try XCTUnwrap(LUTLibrary().url(entry))
            let cube = try Cube.read(url)
            XCTAssertEqual(cube.values.count, cube.dimension * cube.dimension * cube.dimension * 16)
        }
    }

    func testMalformedCubeIsRejected() {
        for value in ["nan", "inf", "header", "0"] {
            XCTAssertThrowsError(try Cube.parse(Data("LUT_3D_SIZE 2\n\(value) 0 0".utf8)))
        }
    }

    func testMetalKernelsArePackaged() {
        XCTAssertNotNil(PhotoKernels.shoulder)
        XCTAssertNotNil(PhotoKernels.lutShoulder)
        XCTAssertNotNil(PhotoKernels.opticalLight)
        XCTAssertNotNil(PhotoKernels.finderCurve)
        XCTAssertNotNil(PhotoKernels.grain)
        XCTAssertNotNil(PhotoKernels.zebra)
        XCTAssertNotNil(PhotoKernels.peaking)
    }

    func testFramingIsCentered() {
        let sensor = CGRect(x: 0, y: 0, width: 3024, height: 4032)
        XCTAssertEqual(FrameShape.native.rect(in: sensor, zoom: 2), CGRect(x: 756, y: 1008, width: 1512, height: 2016))
        XCTAssertEqual(FrameShape.square.rect(in: sensor, zoom: 1), CGRect(x: 0, y: 504, width: 3024, height: 3024))
    }

    func testHighlightsProtectWindowsButIgnoreBareBulbs() {
        var meter = HighlightMeter()
        for _ in 0..<20 { XCTAssertFalse(meter.update(brightFraction: 0.015, clippingFraction: 0.011)) }
        XCTAssertEqual(meter.reserve, 0)
        for _ in 0..<20 { _ = meter.update(brightFraction: 0.5, clippingFraction: 0.3) }
        XCTAssertGreaterThan(meter.reserve, 0.4)
        XCTAssertLessThanOrEqual(meter.reserve, 0.65)
        for _ in 0..<80 { _ = meter.update(brightFraction: 0, clippingFraction: 0) }
        XCTAssertEqual(meter.reserve, 0)
    }

    func testAutoMeterOnlyTamesLiftedMidtonesInDimLight() {
        var indoor = HighlightMeter()
        var outdoor = HighlightMeter()
        var darkSubject = HighlightMeter()
        for _ in 0..<12 {
            _ = indoor.update(brightFraction: 0.1, clippingFraction: 0,
                              middleFraction: 0.9, meteredEV100: 6)
            _ = outdoor.update(brightFraction: 0.1, clippingFraction: 0,
                               middleFraction: 0.9, meteredEV100: 12)
            _ = darkSubject.update(brightFraction: 0.1, clippingFraction: 0,
                                   middleFraction: 0.2, meteredEV100: 6)
        }
        XCTAssertGreaterThan(indoor.reserve, 0)
        XCTAssertEqual(outdoor.reserve, 0)
        XCTAssertEqual(darkSubject.reserve, 0)
    }

    func testShoulderKeepsMidtonesAndCompressesExtendedHighlights() {
        let imaging = Imaging()
        let extent = CGRect(x: 0, y: 0, width: 8, height: 8)
        let mid = CIImage(color: CIColor(red: 0.18, green: 0.18, blue: 0.18, alpha: 1, colorSpace: Imaging.linear)!)
            .cropped(to: extent)
        let highlight = mid.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 4])
        let midOutput = sample(imaging.render(mid, look: Look()), x: 2, context: imaging.context)
        let hiOutput = sample(imaging.render(highlight, look: Look()), x: 2, context: imaging.context)
        XCTAssertEqual(midOutput, 0.18, accuracy: 0.002)
        XCTAssertGreaterThan(hiOutput, 0.9)
        XCTAssertLessThan(hiOutput, 1.0)
    }

    func testSDRPreviewKeepsWhiteAndBrightMidtones() {
        let imaging = Imaging()
        let extent = CGRect(x: 0, y: 0, width: 8, height: 8)
        let levels: [CGFloat] = [0.18, 0.80, 1.0]
        for level in levels {
            let source = CIImage(color: CIColor(red: level, green: level, blue: level, alpha: 1,
                                               colorSpace: Imaging.linear)!).cropped(to: extent)
            let preview = imaging.render(source, look: Look(), tone: .displayReferred)
            XCTAssertEqual(sample(preview, x: 2, context: imaging.context), Float(level), accuracy: 0.002)
        }
    }

    func testMultipleLUTsRetainSeparationBetweenVeryBrightSDRTones() throws {
        let library = LUTLibrary()
        let imaging = Imaging()
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        let inputs: [CGFloat] = [0.82, 0.90, 1]
        for name in ["Early iPhone", "Provia 100F", "Tri-X 400"] {
            let entry = try XCTUnwrap(library.bundled.first { $0.name == name })
            let cube = try Cube.read(XCTUnwrap(library.url(entry)))
            XCTAssertNotNil(cube.highlightCeiling, name)
            let look = Look(name: name, cube: cube)
            let values = inputs.map { brightness in
                let source = CIImage(color: CIColor(red: brightness, green: brightness, blue: brightness,
                                                   alpha: 1, colorSpace: Imaging.linear)!).cropped(to: bounds)
                return sample(imaging.render(source, look: look, tone: .displayReferred), x: 2,
                              context: imaging.context)
            }
            XCTAssertGreaterThan(values[1] - values[0], 0.005, name)
            XCTAssertGreaterThan(values[2] - values[1], 0.005, name)
            XCTAssertLessThan(values[2], 0.995, name)
        }
    }

    func testFinderCurveLearnsTowardPhotoAndStaysBounded() {
        let preview = FinderCurve.quantiles.map { 0.1 + 0.8 * $0 }
        var same = FinderCurve()
        XCTAssertTrue(same.learn(preview: preview, photo: preview))
        for i in 0..<FinderCurve.knotCount {
            XCTAssertEqual(same.knots[i], Float(i) / 16, accuracy: 0.01)
        }
        // 成片中间调比取景亮：曲线抬高，单调、不超过上限、端点不动
        let brighter = preview.map { min(1, $0 + 0.06) }
        var curve = FinderCurve()
        for _ in 0..<12 { XCTAssertTrue(curve.learn(preview: preview, photo: brighter)) }
        XCTAssertEqual(curve.count, 12)
        XCTAssertEqual(curve.value(at: 0.5), 0.56, accuracy: 0.015)
        XCTAssertEqual(curve.knots.last, 1)
        XCTAssertLessThanOrEqual(curve.knots[0], 0.02)
        for i in 1..<FinderCurve.knotCount {
            XCTAssertGreaterThanOrEqual(curve.knots[i], curve.knots[i - 1])
            XCTAssertLessThanOrEqual(abs(curve.knots[i] - Float(i) / 16), FinderCurve.limit + 0.0001)
        }
        // 曝光明显变过的一次拍摄不学
        var guarded = FinderCurve()
        XCTAssertFalse(guarded.learn(preview: preview, photo: preview.map { min(1, $0 + 0.3) }))
        XCTAssertEqual(guarded, FinderCurve())
    }

    func testFinderCurveScalesBrightnessWithoutChangingColorRatios() {
        let imaging = Imaging()
        var curve = FinderCurve()
        curve.knots = curve.knots.enumerated().map { i, x in i == 0 || i == 16 ? x : min(1, x + 0.08) }
        curve.count = 1
        let bounds = CGRect(x: 0, y: 0, width: 4, height: 4)
        let source = CIImage(color: CIColor(red: 0.2, green: 0.1, blue: 0.05, alpha: 1, colorSpace: Imaging.linear)!)
            .cropped(to: bounds)
        var rgba = [Float](repeating: 0, count: 4)
        rgba.withUnsafeMutableBytes {
            imaging.context.render(imaging.calibrated(source, curve: curve), toBitmap: $0.baseAddress!, rowBytes: 16,
                                   bounds: CGRect(x: 1, y: 1, width: 1, height: 1), format: .RGBAf,
                                   colorSpace: Imaging.linear)
        }
        XCTAssertGreaterThan(rgba[0], 0.2)
        XCTAssertEqual(rgba[1] / rgba[0], 0.5, accuracy: 0.01)
        XCTAssertEqual(rgba[2] / rgba[0], 0.25, accuracy: 0.01)
        XCTAssertTrue(imaging.calibrated(source, curve: FinderCurve()) === source)
    }

    func testSmallClippedWindowAndStableRelease() {
        var meter = HighlightMeter()
        for _ in 0..<20 { _ = meter.update(brightFraction: 0.12, clippingFraction: 0.10) }
        XCTAssertGreaterThan(meter.reserve, 0.25)
        for _ in 0..<60 { _ = meter.update(brightFraction: 0.08, clippingFraction: 0.01) }
        XCTAssertEqual(meter.reserve, 0)
    }

    func testPersistentClippingGetsAdditionalHardwareHeadroom() {
        var meter = HighlightMeter()
        for _ in 0..<40 {
            let applied = meter.reserve
            _ = meter.update(brightFraction: 0.35, clippingFraction: 0.15,
                             observedClipping: 0.12, observedBright: 0.15, appliedReserve: applied)
        }
        XCTAssertGreaterThanOrEqual(meter.reserve, 1.125)
        XCTAssertLessThanOrEqual(meter.reserve, 1.25)
        for _ in 0..<20 {
            let applied = meter.reserve
            _ = meter.update(brightFraction: 0.35, clippingFraction: 0.15,
                             observedClipping: 0, observedBright: 0.08, appliedReserve: applied)
        }
        XCTAssertGreaterThanOrEqual(meter.reserve, 1.125)
        for _ in 0..<60 {
            let applied = meter.reserve
            _ = meter.update(brightFraction: 0.05, clippingFraction: 0,
                             observedClipping: 0, observedBright: 0, appliedReserve: applied)
        }
        XCTAssertEqual(meter.reserve, 0)
    }

    func testMeterDistinguishesObservedClippingFromEstimatedClipping() {
        let imaging = Imaging()
        let source = CIImage(color: CIColor(red: 0.8, green: 0.8, blue: 0.8, alpha: 1,
                                           colorSpace: Imaging.linear)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 48, height: 48))
        let stats = imaging.sample(source, protectionEV: 1)
        XCTAssertEqual(stats.observedClipping, 0)
        XCTAssertEqual(stats.clipping, 1)
        XCTAssertEqual(stats.observedBright, 1)
    }

    // 各胶片保持 LUT 原设计的明暗（不统一压暗），同时高光仍有层次。
    func testAllStocksKeepDesignedDensityAndSeparateHighlights() throws {
        let library = LUTLibrary()
        let entries = library.bundled
        XCTAssertEqual(FilmGroup.allCases.map { group in entries.filter { $0.group == group }.count }, [8,5,3,1,0])
        let imaging = Imaging()
        let bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
        let folder = ProcessInfo.processInfo.environment["ZS_FIXTURE_DIR"].map { URL(fileURLWithPath: $0) }
        let backlit = try folder.map { try Data(contentsOf: $0.appendingPathComponent("backlit.dng")) }
        var report = "stock,path,gray18,bright,white\n"
        for entry in entries {
            let url = try XCTUnwrap(library.url(entry))
            let cube = try Cube.read(url)
            var look = Look(name: entry.name, cube: cube)
            for tone in [ImageTone.displayReferred, .sceneLinear] {
                let levels: [CGFloat] = tone == .displayReferred ? [0.18, 0.82, 1] : [0.18, 1, 3]
                let values = levels.map { level -> Float in
                    let source = CIImage(color: CIColor(red: level, green: level, blue: level,
                                                        alpha: 1, colorSpace: Imaging.linear)!).cropped(to: bounds)
                    let output = imaging.render(source, look: look, tone: tone)
                    var rgba = [Float](repeating: 0, count: 4)
                    rgba.withUnsafeMutableBytes {
                        imaging.context.render(output, toBitmap: $0.baseAddress!, rowBytes: 16,
                            bounds: CGRect(x: 2, y: 2, width: 1, height: 1), format: .RGBAf, colorSpace: Imaging.linear)
                    }
                    return 0.2126 * rgba[0] + 0.7152 * rgba[1] + 0.0722 * rgba[2]
                }
                let label = "\(entry.name) \(tone) \(values)"
                XCTAssertGreaterThan(values[0], 0.10, label)
                XCTAssertGreaterThan(values[1] - values[0], 0.3, label)
                XCTAssertGreaterThan(values[2] - values[1], 0.01, label)
                XCTAssertLessThanOrEqual(values[2], 1.0, label)
                if entry.name == "Portra 400" {
                    // 原设计偏亮约 +0.8 档，不能再被压回 18% 灰
                    XCTAssertGreaterThan(values[0], 0.26, label)
                }
                report += "\(entry.name),\(tone),\(values[0]),\(values[1]),\(values[2])\n"
            }
            if let folder, let backlit {
                var settings = RenderSettings()
                look.settings.grain = entry.group.grain(entry.name)
                settings.look = look
                let result = try imaging.developed(backlit, settings: settings, seed: 0)
                let jpeg = try imaging.encode(result, metadata: [:], settings: settings)
                try jpeg.write(to: folder.appendingPathComponent("film-" + entry.name + ".jpg"))
            }
        }
        if let folder {
            try report.write(to: folder.appendingPathComponent("density.csv"), atomically: true, encoding: .utf8)
        }
    }

    func testSyntheticDNGRenderAndExport() throws {
        guard let directory = ProcessInfo.processInfo.environment["ZS_FIXTURE_DIR"] else {
            throw XCTSkip("需要工作流生成的 RGGB DNG")
        }
        let folder = URL(fileURLWithPath: directory, isDirectory: true)
        let imaging = Imaging()
        var report = "# 模拟器成像测试\n\n合成 RGGB DNG，使用 App 的 CIRAWFilter 和 Metal/Core Image 渲染。\n"
        let scenes = ["steps", "color", "mixed-light", "backlit", "night", "high-key"]
        var measurements: [String: [Float]] = [:]
        for name in scenes {
            let data = try Data(contentsOf: folder.appendingPathComponent(name + ".dng"))
            let frame = try imaging.developed(data, settings: RenderSettings(), seed: 0)
            let identity = try imaging.encode(frame, metadata: [:], settings: RenderSettings())
            try identity.write(to: folder.appendingPathComponent(name + "-original.jpg"))
            guard let entry = LUTLibrary().bundled.first(where: { $0.name == "Early iPhone" }),
                  let url = LUTLibrary().url(entry) else { XCTFail("缺少 Early iPhone"); return }
            var styled = RenderSettings()
            styled.look = Look(name: entry.name, cube: try Cube.read(url))
            let early = try imaging.developed(data, settings: styled, seed: 0)
            let jpeg = try imaging.encode(early, metadata: [:], settings: styled)
            try jpeg.write(to: folder.appendingPathComponent(name + "-early-iphone.jpg"))
            report += "\n- \(name)：原片及 Early iPhone 的 JPEG，\(Int(frame.extent.width)) × \(Int(frame.extent.height))。"
            let values = (0..<6).map { step in
                sample(frame, x: frame.extent.width * (CGFloat(step) + 0.5) / 6, context: imaging.context)
            }
            XCTAssertTrue(values.allSatisfy { $0.isFinite && $0 >= 0 && $0 <= 1 })
            measurements[name] = values
            if name == "steps" {
                report += "\n- 灰阶线性红通道：\(values)"
                for i in 1..<values.count { XCTAssertGreaterThan(values[i], values[i - 1]) }
            }
        }
        try report.write(to: folder.appendingPathComponent("report.md"), atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(measurements).write(to: folder.appendingPathComponent("measurements.json"))
    }

    private func sample(_ image: CIImage, x: CGFloat, context: CIContext) -> Float {
        var pixel = [Float](repeating: 0, count: 4)
        pixel.withUnsafeMutableBytes {
            context.render(image, toBitmap: $0.baseAddress!, rowBytes: 16,
                           bounds: CGRect(x: x.rounded(.down), y: image.extent.midY.rounded(.down), width: 1, height: 1),
                           format: .RGBAf, colorSpace: Imaging.linear)
        }
        return pixel[0]
    }
}
