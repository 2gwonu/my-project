import SwiftUI
import CoreVideo
import XCTest
@testable import ZeroSharpCamera

final class ShutterTests: XCTestCase {
    func testLiveMeteringAcrossLightingAndBiasLimits() {
        XCTAssertEqual(LiveMetering.effectiveReserve(userEV: -2.75, requested: -1.5, range: -3...3), -0.25)
        XCTAssertEqual(LiveMetering.effectiveReserve(userEV: -3, requested: -1, range: -3...3), 0)
        for scene: Float in [0, 2, 4, 6, 8, 12] {
            let base = LiveMetering.correction(candidate: 0, baseline: 0, reserve: 0, userEV: 0, frameEV100: scene)
            if scene == 4 || scene == 6 { XCTAssertLessThan(base, -0.53) }
            if scene == 0 || scene == 12 { XCTAssertEqual(base, -1.0 / 3, accuracy: 0.001) }
            for baseline: Float in [0.03, 1, 1.4] {
                let corrected = LiveMetering.correction(candidate: baseline + 1.25, baseline: baseline,
                    reserve: -0.75, userEV: -0.5, frameEV100: scene + 1.25)
                XCTAssertEqual(corrected - baseline - 1.25, base, accuracy: 0.001)
            }
        }
    }

    func testLiveMeteringModes() {
        let spot = LiveMetering(enabled: true, spot: true, manual: false)
        XCTAssertFalse(spot.automatic)
        XCTAssertEqual(spot.pipelineBias(1), -1.0 / 3, accuracy: 0.001)
        for mode in [LiveMetering(enabled: true, spot: true, manual: true),
                     LiveMetering(enabled: false, spot: false, manual: false)] {
            XCTAssertFalse(mode.automatic)
            XCTAssertEqual(mode.pipelineBias(1), 0)
        }
        let whole = LiveMetering(enabled: true, spot: false, manual: false)
        XCTAssertTrue(whole.automatic)
        // 相同场景，三种 DNG 基准和不同拍摄预留。改变用户 EV 不可重复补偿。
        for baseline: Float in [0.03, 1, 1.4] {
            for reserve: Float in [0, -0.7, -1.5] {
                for user: Float in [-1, 0, 1] {
                    let physical = user + reserve - baseline
                    let bias = whole.pipelineBias(user)
                    let ev = LiveMetering.correction(candidate: -physical, baseline: baseline,
                                                     reserve: reserve, userEV: bias)
                    XCTAssertEqual(physical + ev + bias, user - 1.0 / 3, accuracy: 0.001)
                }
            }
        }
        XCTAssertEqual(LiveMetering.correction(candidate: 2, baseline: 0, reserve: 0, userEV: 0),
                       -1.0 / 6, accuracy: 0.001)
        XCTAssertEqual(LiveMetering.correction(candidate: -1, baseline: 0, reserve: 0, userEV: 0), -1)
    }

    func testNaturalAutoBrightness() throws {
        // 固定线性输入，对照 e602d2f 的自动曝光。普通光线最多回收 1/3 档。
        func exposure(_ level: Float, _ high: Float, _ rows: Int, _ ev100: Float,
                      protect: Bool = true) throws -> Float {
            var pixels = [Float]()
            for i in 0..<10_000 {
                let y = i < rows * 100 ? high : level
                pixels += [y, y, y * (rows == 0 ? 1 : 0.68), 1]
            }
            return try XCTUnwrap(AutoExposure.compute(rgba: pixels, width: 100, height: 100,
                whiteLevel: 1, contrast: 1.25, frameEV100: ev100, protectBrightAreas: protect))
        }
        XCTAssertEqual(try exposure(0.12, 0.32, 20, 7), 0.269 - 0.31, accuracy: 0.03)
        XCTAssertEqual(try exposure(0.12, 0.32, 20, 7, protect: false), 0.412 - 0.33, accuracy: 0.03)
        XCTAssertEqual(try exposure(0.13, 0.36, 20, 12), 0.869 - 0.33, accuracy: 0.03)
        XCTAssertEqual(try exposure(0.08, 0.24, 22, 4), 0.352 - 0.14, accuracy: 0.03)
        XCTAssertEqual(try exposure(0.015, 0.055, 20, 1), 2.009, accuracy: 0.03)
        XCTAssertEqual(try exposure(0.025, 0.95, 18, 10), 0.600, accuracy: 0.03)
        XCTAssertEqual(try exposure(0.4, 0.4, 0, 15), 0.938, accuracy: 0.03)
    }

    func testAutomaticMeteringAcrossBrightTableEdges() throws {
        func exposure(_ count: Int, _ high: Float, protect: Bool = true) throws -> Float {
            var pixels = [Float]()
            for i in 0..<10_000 {
                let y: Float = i < count ? high : 0.04
                pixels += [y, y * 0.86, y * 0.67, 1]
            }
            return try XCTUnwrap(AutoExposure.compute(rgba: pixels, width: 100, height: 100,
                whiteLevel: 1, contrast: 1.25, frameEV100: 10, protectBrightAreas: protect))
        }
        for protect in [true, false] {
            let before = try exposure(4990, 0.5, protect: protect)
            let after = try exposure(5010, 0.5, protect: protect)
            XCTAssertEqual(before, after, accuracy: 0.12)
        }
        let below = try exposure(2000, 0.969)
        let above = try exposure(2000, 0.971)
        XCTAssertEqual(below, above, accuracy: 0.1)
        XCTAssertLessThan(above, try exposure(0, 0.971) - 1)
    }

    func testBrightTableWithDarkForeground() throws {
        func reading(_ dark: UInt8, count: Int, rgb: [UInt8]) throws -> HighlightMeasurement {
            let pixels = Array(repeating: [dark, dark, dark, 255], count: 100 - count)
                + Array(repeating: rgb + [255], count: count)
            return try XCTUnwrap(HighlightMeasurement.measure(rgba8: pixels.flatMap { $0 }))
        }
        let table = try reading(44, count: 18, rgb: [248, 240, 218])
        XCTAssertEqual(table.clipped, 0)
        XCTAssertEqual(table.brightSurface, 0.18, accuracy: 0.001)
        let guardEV = HighlightGuard()
        XCTAssertEqual(guardEV.update(table, iso: 125), -0.5)
        for _ in 0..<10 { XCTAssertEqual(guardEV.update(table, iso: 125), -0.5) }
        let dim = try reading(64, count: 0, rgb: [0, 0, 0])
        for _ in 0..<15 { _ = guardEV.update(dim, iso: 125) }
        XCTAssertEqual(guardEV.bias, 0, accuracy: 0.001)
        guardEV.reset()
        XCTAssertEqual(guardEV.update(table, iso: 3200), -0.3)
        for sample in [try reading(226, count: 18, rgb: [242, 242, 242]),
                       try reading(14, count: 18, rgb: [242, 242, 242]),
                       try reading(44, count: 1, rgb: [242, 242, 242]),
                       try reading(44, count: 18, rgb: [248, 116, 44])] {
            guardEV.reset()
            XCTAssertEqual(guardEV.update(sample, iso: 125), 0)
        }
    }

    @MainActor
    func testIPhone15ProLensSelection() async {
        let model = CameraViewModel(canWritePhotos: { true })
        model.lenses = [LensOption(kind: .ultraWide, label: "0.5", zoom: 0.5),
                        LensOption(kind: .wide, label: "1", zoom: 1),
                        LensOption(kind: .wide2x, label: "2", zoom: 2),
                        LensOption(kind: .tele, label: "3", zoom: 3)]
        XCTAssertEqual(model.bestLens(for: 0.5), .ultraWide)
        XCTAssertEqual(model.bestLens(for: 1), .wide)
        XCTAssertEqual(model.bestLens(for: 2), .wide)
        XCTAssertEqual(model.bestLens(for: 3), .tele)
        model.setZoom(2, interactive: false)
        XCTAssertEqual(model.crop, 2)
        XCTAssertFalse(model.lensSwitching)
    }

    func testPhysicalTeleZoom() {
        XCTAssertEqual(LensOption.teleZoom(triple: [2, 10], dual: []), 5)
        XCTAssertEqual(LensOption.teleZoom(triple: [2, 6], dual: []), 3)
        XCTAssertEqual(LensOption.teleZoom(triple: [2, 5], dual: []), 2.5)
        XCTAssertEqual(LensOption.teleZoom(triple: [], dual: [2]), 2)
        XCTAssertEqual(LensOption.teleZoom(triple: [], dual: []), 3)
    }

    @MainActor
    func testRapidReturnToMainLens() async {
        let model = CameraViewModel(canWritePhotos: { true })
        model.lenses = [LensOption(kind: .ultraWide, label: "0.5", zoom: 0.5),
                        LensOption(kind: .wide, label: "1", zoom: 1),
                        LensOption(kind: .tele, label: "3", zoom: 3)]
        model.setZoom(0.5, interactive: false)
        model.setZoom(1, interactive: false)
        model.camera.onLensChanged?(.ultraWide, true, -2...2)
        for _ in 0..<20 where model.currentLens != .ultraWide { await Task.yield() }
        XCTAssertEqual(model.currentLens, .ultraWide)
        XCTAssertTrue(model.lensSwitching)
        XCTAssertFalse(model.canShoot)
        model.camera.onLensChanged?(.wide, true, -2...2)
        for _ in 0..<20 where model.lensSwitching { await Task.yield() }
        XCTAssertEqual(model.currentLens, .wide)
        XCTAssertEqual(model.crop, 1)
        XCTAssertFalse(model.lensSwitching)
    }

    func testHighlightStatisticsRejectFramesDuringExposureTransition() {
        let sample = MeteringSample(iso: 200, seconds: 1.0 / 60, deviceTime: 15.5)
        XCTAssertTrue(sample.follows(15.5))
        XCTAssertFalse(sample.follows(15.6))
        XCTAssertFalse(MeteringSample(iso: 200, seconds: 1.0 / 60).follows(15.5))
        XCTAssertTrue(sample.matches(iso: 204, seconds: 1.0 / 60))
        XCTAssertFalse(sample.matches(iso: 400, seconds: 1.0 / 120))
        XCTAssertFalse(sample.matches(iso: 200, seconds: 1.0 / 30))
        XCTAssertFalse(sample.matches(iso: .nan, seconds: 1.0 / 60))
    }

    func testOldLensFrameCannotChangeMetering() throws {
        let preview = PreviewProcessor(context: GPU.makeContext())
        var raw: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &raw), kCVReturnSuccess)
        let buffer = try XCTUnwrap(raw)
        var state = PreviewState()
        state.paused = true
        for lens in [LensKind.wide, .ultraWide, .tele] {
            state.lens = lens
            preview.setMetering(CameraMetering(lens: lens, mode: .continuous,
                                               userEV: 0, reserve: -0.7, protect: true))
            preview.update(state)
            XCTAssertNil(preview.currentExposureKey)
            preview.process(pixelBuffer: buffer, exposureKey: 7, lens: lens)
            XCTAssertEqual(preview.currentExposureKey, 7)
            preview.process(pixelBuffer: buffer, exposureKey: 2, lens: lens == .wide ? .tele : .wide)
            XCTAssertEqual(preview.currentExposureKey, 7)
            let spot = CameraMetering(lens: lens, mode: .spot,
                                       userEV: 1, reserve: -0.7, protect: true)
            XCTAssertEqual(spot.reserve, 0)
            XCTAssertFalse(spot.protect)
            preview.setMetering(spot)
            preview.update(state)
            XCTAssertNil(preview.currentExposureKey)
        }
    }

    @MainActor
    func testSettingsBlocksHardwareShutter() async {
        let model = CameraViewModel(canWritePhotos: { true })
        model.phase = .ready
        model.previewPaused = true
        XCTAssertFalse(model.canShoot)
        model.shutterPressed()
        XCTAssertEqual(model.processingCount, 0)
        model.previewPaused = false
        XCTAssertTrue(model.canShoot)
    }

    @MainActor
    func testDeniedWriteStopsCapture() async {
        let model = CameraViewModel(canWritePhotos: { false })
        model.phase = .ready
        XCTAssertTrue(model.canShoot)
        model.shutterPressed()
        XCTAssertNotNil(model.toast)
        XCTAssertEqual(model.countdown, 0)
        model.shutter()
        XCTAssertEqual(model.processingCount, 0)
    }

    @MainActor
    func testBackgroundCancelsCountdown() async {
        let model = CameraViewModel(canWritePhotos: { true })
        model.phase = .ready
        let original = model.settings.selfTimer
        defer { model.settings.selfTimer = original }
        model.settings.selfTimer = 3
        model.shutterPressed()
        XCTAssertEqual(model.countdown, 3)
        model.scenePhaseChanged(.inactive)
        XCTAssertFalse(model.canShoot)
        model.scenePhaseChanged(.background)
        model.scenePhaseChanged(.active)
        await Task.yield()
        XCTAssertEqual(model.countdown, 0)
        XCTAssertEqual(model.processingCount, 0)
    }
}
