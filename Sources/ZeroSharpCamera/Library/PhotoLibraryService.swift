import CoreLocation
import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

/// 每张照片拍摄时的信息（用于“重新冲洗”时还原曝光补偿和 2x 裁切）
struct CaptureRecord: Codable {
    let biasEV: Float
    let lens: String
    /// 中心裁切倍数（连续变焦）；旧记录没有这一项，按镜头推算
    var crop: Double? = nil
    let styleName: String
    let hasDNG: Bool
    let date: Date
    /// DNG 无法作为附加资源和 JPEG 合并时，会单独存成一张照片；这里记下它的 ID，供“重新冲洗”读取
    var dngAssetID: String? = nil
    /// 拍摄时实际用到的白平衡校正增益 [r, g, b]；重新冲洗时沿用，保证颜色和原片一致
    var wbGains: [Float]? = nil
    /// 拍摄时实际用到的 RAW 白平衡 [色温 K, 色调]（自动白平衡在 RAW 解码时求解的结果）
    var wbNeutral: [Float]? = nil
    /// 拍摄时是点按测光（成片没有做自动亮度）；重新冲洗时保持一致
    var spotMetered: Bool? = nil
    /// 拍摄时故意少曝的量（EV，≤ 0）；重新冲洗时自动亮度按它判断场景本来的明暗
    var captureOffset: Float? = nil
    /// 画幅（"3:2" 等）；旧记录没有这一项 = 4:3
    var aspect: String? = nil
    /// 成片左右镜像了（前置摄像头 + 镜像）；重新冲洗时保持一致
    var mirrored: Bool? = nil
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

/// 一次保存的结果
struct SavedAsset: Sendable {
    let id: String                 // JPEG/HEIC 所在的照片
    let dngAssetID: String?        // DNG 单独保存时的照片 ID（合并保存成功时为 nil）
    let dngSeparate: Bool          // 是否因为合并失败而改成分开保存
    let dngFailed: Bool            // DNG 是否最终没能保存
    let pairError: String?         // 合并保存失败的原因（显示给用户）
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

    /// 保存 JPEG/HEIC（主资源）+ 可选 DNG（附加资源 .alternatePhoto）。
    /// location：只有设置里打开“记录拍摄地点”才会传进来，写进相册的照片位置；nil = 不写位置。
    ///
    /// ⚠️ 相册有时会拒绝把 DNG 作为 JPEG 的附加资源（实测出现过 PHPhotosErrorDomain 3300）。
    /// 原因 Apple 没有文档说明；这时自动改为：JPEG 单独存一张，DNG 再单独存一张（相册里会看到两张），
    /// 并明确提示，不会丢照片。
    static func save(encoded: Data, uti: String, dng: Data?, location: CLLocation? = nil,
                     completion: @escaping @Sendable (Result<SavedAsset, Error>) -> Void) {
        guard canWrite else {
            completion(.failure(PhotoLibraryError.notAuthorized))
            return
        }
        // 按 Apple 示例的做法：照片用 Data 添加，DNG 先写成临时 .dng 文件再用文件 URL 添加（shouldMoveFile）。
        // 开发者论坛有报告：DNG 用 Data 作为 .alternatePhoto 添加会被拒绝，用文件 URL 才能成功配对。
        var pair: [NewResource] = [NewResource(type: .photo, source: .data(encoded), uti: uti)]
        var tempURL: URL?
        if let dng {
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString)
                .appendingPathExtension("dng")
            do {
                try dng.write(to: url, options: .atomic)
                tempURL = url
                pair.append(NewResource(type: .alternatePhoto, source: .file(url), uti: nil))
            } catch {
                pair.append(NewResource(type: .alternatePhoto, source: .data(dng), uti: rawUTI))
            }
        }
        create(resources: pair, location: location) { result in
            if let tempURL { try? FileManager.default.removeItem(at: tempURL) }   // 成功时已被移走，失败时清理
            switch result {
            case .success(let id):
                completion(.success(SavedAsset(id: id, dngAssetID: nil, dngSeparate: false,
                                               dngFailed: false, pairError: nil)))
            case .failure(let pairError):
                guard let dng else {
                    completion(.failure(PhotoLibraryError.saveFailed(describe(pairError))))
                    return
                }
                // 合并失败 → 分开保存（不丢照片）
                create(resources: [NewResource(type: .photo, source: .data(encoded), uti: uti)],
                       location: location) { mainResult in
                    switch mainResult {
                    case .failure(let error):
                        completion(.failure(PhotoLibraryError.saveFailed(describe(error))))
                    case .success(let id):
                        create(resources: [NewResource(type: .photo, source: .data(dng), uti: rawUTI)],
                               location: location) { dngResult in
                            let dngID = try? dngResult.get()
                            completion(.success(SavedAsset(id: id, dngAssetID: dngID, dngSeparate: true,
                                                           dngFailed: dngID == nil,
                                                           pairError: describe(pairError))))
                        }
                    }
                }
            }
        }
    }

    static let rawUTI = "com.adobe.raw-image"

    private static func describe(_ error: Error) -> String {
        let ns = error as NSError
        return "\(ns.localizedDescription)（\(ns.domain) \(ns.code)）"
    }

    enum ResourceSource {
        case data(Data)
        case file(URL)
    }

    struct NewResource {
        let type: PHAssetResourceType
        let source: ResourceSource
        let uti: String?
    }

    /// 用给定的资源新建一张照片，返回它的 localIdentifier
    private static func create(resources: [NewResource], location: CLLocation? = nil,
                               completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        let box = PlaceholderBox()
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = Date()
            if let location { request.location = location }
            for r in resources {
                let options = PHAssetResourceCreationOptions()
                if let uti = r.uti { options.uniformTypeIdentifier = uti }
                switch r.source {
                case .data(let data):
                    request.addResource(with: r.type, data: data, options: options)
                case .file(let url):
                    options.shouldMoveFile = true
                    request.addResource(with: r.type, fileURL: url, options: options)
                }
            }
            box.id = request.placeholderForCreatedAsset?.localIdentifier
        }, completionHandler: { success, error in
            if success, let id = box.id {
                completion(.success(id))
            } else {
                completion(.failure(error ?? PhotoLibraryError.saveFailed("未知错误")))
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
            ?? resources.first { $0.uniformTypeIdentifier == rawUTI }
    }

    static func loadDNG(id: String, completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
        guard let resource = dngResource(for: id) else {
            completion(.failure(PhotoLibraryError.noDNG))
            return
        }
        loadData(resource, completion: completion)
    }

    /// 照片的主资源（本 App 存的 JPEG/HEIC 成片）；返回数据和文件扩展名
    static func loadMainPhoto(id: String, completion: @escaping @Sendable (Result<(Data, String), Error>) -> Void) {
        guard let asset = asset(for: id),
              let resource = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo }) else {
            completion(.failure(PhotoLibraryError.loadFailed))
            return
        }
        let ext = UTType(resource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "jpg"
        loadData(resource) { result in completion(result.map { ($0, ext == "jpeg" ? "jpg" : ext) }) }
    }

    private static func loadData(_ resource: PHAssetResource, completion: @escaping @Sendable (Result<Data, Error>) -> Void) {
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
