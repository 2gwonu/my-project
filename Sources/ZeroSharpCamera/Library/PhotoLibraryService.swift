import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

/// 每张照片拍摄时的信息（用于“重新冲洗”时还原曝光补偿和 2x 裁切）
struct CaptureRecord: Codable {
    let biasEV: Float
    let lens: String
    let styleName: String
    let hasDNG: Bool
    let date: Date
}

final class CaptureRecordStore {
    private let idsKey = "capturedAssetIDs.v1"
    private let recordsKey = "captureRecords.v1"
    private(set) var ids: [String]
    private var records: [String: CaptureRecord]

    init() {
        ids = UserDefaults.standard.stringArray(forKey: idsKey) ?? []
        if let data = UserDefaults.standard.data(forKey: recordsKey),
           let decoded = try? JSONDecoder().decode([String: CaptureRecord].self, from: data) {
            records = decoded
        } else {
            records = [:]
        }
    }

    func add(id: String, record: CaptureRecord) {
        ids.removeAll { $0 == id }
        ids.insert(id, at: 0)
        if ids.count > 500 {
            for old in ids.suffix(from: 500) { records[old] = nil }
            ids = Array(ids.prefix(500))
        }
        records[id] = record
        save()
    }

    func remove(id: String) {
        ids.removeAll { $0 == id }
        records[id] = nil
        save()
    }

    func record(for id: String) -> CaptureRecord? { records[id] }

    private func save() {
        UserDefaults.standard.set(ids, forKey: idsKey)
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: recordsKey)
        }
    }
}

enum PhotoLibraryError: LocalizedError {
    case notAuthorized
    case saveFailed(String)
    case noDNG
    case loadFailed

    var errorDescription: String? {
        switch self {
        case .notAuthorized: return "没有相册权限，请到「设置 → 隐私与安全性 → 照片」中允许零锐化相机访问。"
        case .saveFailed(let msg): return "保存到相册失败：\(msg)"
        case .noDNG: return "这张照片没有保存 DNG 原片，无法重新冲洗。"
        case .loadFailed: return "读取照片失败。"
        }
    }
}

final class PlaceholderBox {
    var id: String?
}

enum PhotoLibraryService {

    static func requestAuthorization(_ completion: @escaping @Sendable (PHAuthorizationStatus) -> Void) {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        if status == .notDetermined {
            PHPhotoLibrary.requestAuthorization(for: .readWrite) { completion($0) }
        } else {
            completion(status)
        }
    }

    static var canWrite: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let add = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        return s == .authorized || s == .limited || add == .authorized
    }

    static var canRead: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    /// 保存 JPEG/HEIC（主资源）+ 可选 DNG（附加资源 .alternatePhoto）。不写位置信息。
    static func save(encoded: Data, uti: String, dng: Data?,
                     completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        guard canWrite else {
            completion(.failure(PhotoLibraryError.notAuthorized))
            return
        }
        let box = PlaceholderBox()
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = Date()
            let main = PHAssetResourceCreationOptions()
            main.uniformTypeIdentifier = uti
            request.addResource(with: .photo, data: encoded, options: main)
            if let dng {
                let raw = PHAssetResourceCreationOptions()
                raw.uniformTypeIdentifier = "com.adobe.raw-image"
                request.addResource(with: .alternatePhoto, data: dng, options: raw)
            }
            box.id = request.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { success, error in
            if success, let id = box.id {
                completion(.success(id))
            } else {
                completion(.failure(PhotoLibraryError.saveFailed(error?.localizedDescription ?? "未知错误")))
            }
        })
    }

    static func asset(for id: String) -> PHAsset? {
        guard canRead else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    static func loadImage(id: String, targetSize: CGSize, completion: @escaping @Sendable (UIImage?) -> Void) {
        guard let asset = asset(for: id) else {
            completion(nil)
            return
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = true
        options.resizeMode = .exact
        PHImageManager.default().requestImage(for: asset, targetSize: targetSize, contentMode: .aspectFit,
                                              options: options) { image, _ in
            completion(image)
        }
    }

    static func dngResource(for id: String) -> PHAssetResource? {
        guard let asset = asset(for: id) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first { $0.type == .alternatePhoto }
            ?? resources.first { $0.uniformTypeIdentifier == "com.adobe.raw-image" }
    }

    static func loadDNG(id: String, completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
        guard let resource = dngResource(for: id) else {
            completion(.failure(PhotoLibraryError.noDNG))
            return
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let buffer = DataBuffer()
        PHAssetResourceManager.default().requestData(for: resource, options: options, dataReceivedHandler: { chunk in
            buffer.append(chunk)
        }, completionHandler: { error in
            if let error {
                completion(.failure(error))
            } else {
                completion(.success(buffer.data))
            }
        })
    }
}

final class DataBuffer {
    private let lock = NSLock()
    private var storage = Data()

    func append(_ d: Data) {
        lock.lock()
        storage.append(d)
        lock.unlock()
    }

    var data: Data {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}
