import CoreLocation
import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers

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
                     capturedAt: Date = Date(),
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
        create(resources: pair, location: location, capturedAt: capturedAt) { result in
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
                       location: location, capturedAt: capturedAt) { mainResult in
                    switch mainResult {
                    case .failure(let error):
                        completion(.failure(PhotoLibraryError.saveFailed(describe(error))))
                    case .success(let id):
                        create(resources: [NewResource(type: .photo, source: .data(dng), uti: rawUTI)],
                               location: location, capturedAt: capturedAt) { dngResult in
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
    private static func create(resources: [NewResource], location: CLLocation? = nil, capturedAt: Date,
                               completion: @escaping @Sendable (Result<String, Error>) -> Void) {
        let box = PlaceholderBox()
        PHPhotoLibrary.shared().performChanges({
            let request = PHAssetCreationRequest.forAsset()
            request.creationDate = capturedAt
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

    /// 让 Photos 直接写文件，避免同时把成片和完整 DNG 载入内存。
    static func exportOriginals(id: String, dngID: String, directory: URL) async throws -> [URL] {
        guard let asset = asset(for: id),
              let photo = PHAssetResource.assetResources(for: asset).first(where: { $0.type == .photo })
        else { throw PhotoLibraryError.loadFailed }
        guard let raw = dngResource(for: dngID) else { throw PhotoLibraryError.noDNG }
        let ext = UTType(photo.uniformTypeIdentifier)?.preferredFilenameExtension ?? "jpg"
        let main = directory.appendingPathComponent("app." + (ext == "jpeg" ? "jpg" : ext))
        let dng = directory.appendingPathComponent("app.dng")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        for (resource, url) in [(photo, main), (raw, dng)] {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                    if let error { continuation.resume(throwing: error) }
                    else { continuation.resume() }
                }
            }
        }
        return [main, dng]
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
