import Combine
import XCTest
@testable import ZeroSharpCamera

final class ShutterTests: XCTestCase {
    @MainActor
    func testShutterWithoutPreviewReportsUnavailableAndCanBeRetried() async {
        let model = CameraModel()
        let firstFailure = expectation(description: "First tap returns an error without frames")
        let errorMessages = [CameraError.notReady.localizedDescription, CameraError.denied.localizedDescription]
        let first = model.$status.filter { errorMessages.contains($0) }
            .prefix(1).sink { _ in firstFailure.fulfill() }

        model.shoot(timer: 0)
        XCTAssertTrue(model.shutterPending)
        await fulfillment(of: [firstFailure], timeout: 3)
        XCTAssertFalse(model.shutterPending)
        first.cancel()

        let retryFailure = expectation(description: "Second tap reaches the session")
        let retry = model.$status.dropFirst().filter { errorMessages.contains($0) }
            .prefix(1).sink { _ in retryFailure.fulfill() }

        model.shoot(timer: 0)
        XCTAssertTrue(model.shutterPending)
        await fulfillment(of: [retryFailure], timeout: 3)
        XCTAssertFalse(model.shutterPending)
        retry.cancel()
    }

    @MainActor
    func testSecondTapCancelsTimerBeforeSessionRequest() {
        let model = CameraModel()
        model.shoot(timer: 3)
        XCTAssertEqual(model.countdown, 3)
        model.shoot(timer: 3)
        XCTAssertEqual(model.countdown, 0)
        XCTAssertFalse(model.shutterPending)
    }
}
