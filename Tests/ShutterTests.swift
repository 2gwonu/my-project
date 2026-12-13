import SwiftUI
import CoreVideo
import XCTest
@testable import ZeroSharpCamera

final class ShutterTests: XCTestCase {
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

    func testOldLensFrameCannotChangeMetering() throws {
        let preview = PreviewProcessor(context: GPU.makeContext())
        var raw: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, 64, 64, kCVPixelFormatType_32BGRA, nil, &raw), kCVReturnSuccess)
        let buffer = try XCTUnwrap(raw)
        var state = PreviewState()
        state.paused = true
        for lens in [LensKind.wide, .ultraWide, .tele] {
            state.lens = lens
            preview.update(state)
            XCTAssertNil(preview.currentExposureKey)
            preview.process(pixelBuffer: buffer, exposureKey: 7, lens: lens)
            XCTAssertEqual(preview.currentExposureKey, 7)
            preview.process(pixelBuffer: buffer, exposureKey: 2, lens: lens == .wide ? .tele : .wide)
            XCTAssertEqual(preview.currentExposureKey, 7)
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
