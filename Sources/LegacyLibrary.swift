import Foundation
import Photos
import SwiftUI
import UniformTypeIdentifiers

struct LegacyPhoto: Identifiable {
    struct Record: Decodable {
        let lens: String?
        let crop: Double?
        let styleName: String?
        let date: Date?
        let aspect: String?
        let dngAssetID: String?
    }

    let id: String
    let record: Record?

    static func load() -> [LegacyPhoto] {
        struct Row: Decodable {
            var id: String
            var record: Record?
        }

        let defaults = UserDefaults.standard
        let ids = defaults.stringArray(forKey: "capturedAssetIDs.v1") ?? []
        let old = defaults.data(forKey: "captureRecords.v1").flatMap {
            try? JSONDecoder().decode([String: Record].self, from: $0)
        } ?? [:]
        let legacyFolder = URL.applicationSupportDirectory.appendingPathComponent("CaptureRecords", isDirectory: true)
        let batches = (try? FileManager.default.contentsOfDirectory(at: legacyFolder, includingPropertiesForKeys: nil)) ?? []
        var results = Dictionary(uniqueKeysWithValues: Set(ids).map { ($0, LegacyPhoto(id: $0, record: old[$0])) })
        for file in batches where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let rows = try? JSONDecoder().decode([Row].self, from: data) else { continue }
            for row in rows { results[row.id] = LegacyPhoto(id: row.id, record: row.record) }
        }
        return results.values.sorted {
            let lhs = $0.record?.date ?? .distantPast
            let rhs = $1.record?.date ?? .distantPast
            return lhs == rhs ? $0.id < $1.id : lhs > rhs
        }
    }

    var title: String {
        [record?.styleName, record?.date?.formatted(date: .abbreviated, time: .shortened)]
            .compactMap { $0 }.joined(separator: " · ")
    }

    func asset() -> PHAsset? {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject
    }

    func dng() async throws -> Data {
        let id = record?.dngAssetID ?? id
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject,
              let raw = PHAssetResource.assetResources(for: asset).first(where: {
                  UTType($0.uniformTypeIdentifier)?.conforms(to: .rawImage) == true ||
                      $0.originalFilename.lowercased().hasSuffix(".dng")
              }) else { throw CameraError.decode }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".dng")
        defer { try? FileManager.default.removeItem(at: url) }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: raw, toFile: url, options: options) { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        return try Data(contentsOf: url)
    }
}

struct LegacyPhotoView: View {
    let photo: LegacyPhoto
    let develop: () -> Void
    @State private var preview: UIImage?
    @State private var unavailable = false
    @State private var request: PHImageRequestID?

    var body: some View {
        ScrollView {
            if let preview {
                Image(uiImage: preview).resizable().scaledToFit()
            } else if unavailable {
                Text("无法读取此照片。请检查系统相册权限和照片状态。").padding()
            } else {
                ProgressView().padding()
            }
            Text(photo.title).font(.caption).padding()
            if !unavailable {
                Button("使用当前风格重新冲洗 DNG", action: develop).padding()
            }
        }
        .task {
            let permission = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard !Task.isCancelled else { return }
            guard permission == .authorized || permission == .limited, let asset = photo.asset() else {
                unavailable = true
                return
            }
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.deliveryMode = .opportunistic
            request = PHImageManager.default().requestImage(
                for: asset, targetSize: CGSize(width: 1600, height: 1600), contentMode: .aspectFit,
                options: options
            ) { image, info in
                DispatchQueue.main.async {
                    if let image { preview = image }
                    else if info?[PHImageErrorKey] != nil { unavailable = true }
                }
            }
        }
        .onDisappear {
            if let request { PHImageManager.default().cancelImageRequest(request) }
        }
    }
}
