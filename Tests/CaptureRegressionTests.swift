import Foundation
import XCTest
@testable import ZeroSharpCamera

final class CaptureRegressionTests: XCTestCase {
    func testCapacity() {
        XCTAssertTrue(CapturePolicy.hasCapacity(pending: 2, highResolution: false))
        XCTAssertFalse(CapturePolicy.hasCapacity(pending: 3, highResolution: false))
        XCTAssertTrue(CapturePolicy.hasCapacity(pending: 0, highResolution: true))
        XCTAssertFalse(CapturePolicy.hasCapacity(pending: 1, highResolution: true))
    }

    func testMigrationAndRetention() throws {
        let key = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer {
            defaults.removePersistentDomain(forName: key)
            try? FileManager.default.removeItem(at: dir)
        }
        let ids = (0..<500).map { "old-\($0)" }
        var record = CaptureRecord(biasEV: -1, lens: "wide", styleName: "test", hasDNG: true,
                                   date: Date(), dngAssetID: "raw", spotMetered: true)
        defaults.set(ids, forKey: "capturedAssetIDs.v1")
        defaults.set(try JSONEncoder().encode([ids.last!: record]), forKey: "captureRecords.v1")
        let store = CaptureRecordStore(directory: dir, defaults: defaults)
        XCTAssertNil(store.storageError)
        XCTAssertEqual(store.ids, ids)
        XCTAssertNil(defaults.object(forKey: "capturedAssetIDs.v1"))
        record.spotMetered = nil
        for i in 0..<20 {
            record.autoBrightness = i.isMultiple(of: 2)
            store.add(id: "new-\(i)", record: record)
        }
        store.remove(id: ids[42])
        let reopened = CaptureRecordStore(directory: dir, defaults: defaults)
        XCTAssertNil(reopened.storageError)
        XCTAssertEqual(reopened.ids.count, 519)
        XCTAssertEqual(reopened.ids.first, "new-19")
        XCTAssertFalse(reopened.ids.contains(ids[42]))
        let old = try XCTUnwrap(reopened.record(for: ids.last!))
        XCTAssertEqual(old.dngAssetID, "raw")
        XCTAssertFalse(old.effectiveBrightness(fallback: true))
        XCTAssertFalse(try XCTUnwrap(reopened.record(for: "new-19")).effectiveBrightness(fallback: true))
        XCTAssertTrue(try XCTUnwrap(reopened.record(for: "new-18")).effectiveBrightness(fallback: false))
    }

    func testOutOfOrderSaves() throws {
        let key = UUID().uuidString
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(key)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: key))
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CaptureRecordStore(directory: dir, defaults: defaults)
        for n in [3, 1, 2] {
            store.add(id: String(n), record: CaptureRecord(biasEV: 0, lens: "wide",
                styleName: "test", hasDNG: true, date: Date(timeIntervalSince1970: Double(n))))
        }
        XCTAssertEqual(store.ids, ["3", "2", "1"])
        XCTAssertEqual(CaptureRecordStore(directory: dir, defaults: defaults).ids, store.ids)
    }

    func testStreamingLUT() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let n = 129
        var text = "LUT_3D_SIZE \(n)\r\n"
        for b in 0..<n {
            text += String(repeating: "0 1 \(b)\n", count: n * n)
        }
        text.removeLast()
        try Data(text.utf8).write(to: url)
        let lut = try CubeLUTParser.parse(url: url)
        XCTAssertEqual(lut.resampledFrom, n)
        XCTAssertEqual(lut.size, 64)
        for b in 0..<64 {
            XCTAssertEqual(lut.values[3 * 64 * 64 * b + 2], Float(b) * 128 / 63, accuracy: 0.0001)
        }
    }

    func testInvalidLUT() {
        for text in ["LUT_3D_SIZE 257\n0 0 0", "LUT_3D_SIZE 2\n1 1 1", "LUT_3D_SIZE 2\n0 1 nan"] {
            XCTAssertThrowsError(try CubeLUTParser.parse(data: Data(text.utf8)))
        }
    }
}
