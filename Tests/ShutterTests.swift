import SwiftUI
import XCTest
@testable import ZeroSharpCamera

final class ShutterTests: XCTestCase {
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
