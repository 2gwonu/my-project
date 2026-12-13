import Foundation
import ImageIO
import Photos
import UIKit

struct CaptureFraming: Codable {
    let zoom: CGFloat
    let shape: FrameShape
}

struct SavedCapture: Identifiable {
    let directory: URL
    let image: URL
    let raw: URL?
    var id: String { directory.lastPathComponent }

    var framing: CaptureFraming {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("framing.json")),
              let framing = try? JSONDecoder().decode(CaptureFraming.self, from: data) else {
            return CaptureFraming(zoom: 1, shape: .native)
        }
        return framing
    }

    var note: String {
        (try? String(contentsOf: directory.appendingPathComponent("capture.txt"), encoding: .utf8)) ?? ""
    }

    func thumbnail(maxSize: Int) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(image as CFURL, nil),
              let bitmap = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: maxSize,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: bitmap)
    }
}

enum CaptureVault {
    static let root = URL.applicationSupportDirectory.appendingPathComponent("PhotosV2", isDirectory: true)

    static func save(_ encoded: Data, dng: Data?, metadata: [String: Any],
                     settings: RenderSettings) throws -> SavedCapture {
        let manager = FileManager.default
        try manager.createDirectory(at: root, withIntermediateDirectories: true)
        let name = UUID().uuidString
        let staging = root.appendingPathComponent("." + name, isDirectory: true)
        let destination = root.appendingPathComponent(name, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        let imageName = settings.jpeg ? "photo.jpg" : "photo.heic"
        try encoded.write(to: staging.appendingPathComponent(imageName))
        try dng?.write(to: staging.appendingPathComponent("original.dng"))
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any] ?? [:]
        let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [Int])?.first
        let exposure = exif[kCGImagePropertyExifExposureTime as String] as? Double
        let note = [
            Date.now.formatted(date: .numeric, time: .standard),
            settings.look.name + " · " + settings.shape.rawValue,
            iso.map { "ISO \($0)" },
            exposure.map { String(format: "%.5f s", $0) }
        ].compactMap { $0 }.joined(separator: "\n")
        try note.write(to: staging.appendingPathComponent("capture.txt"), atomically: true, encoding: .utf8)
        let framing = try JSONEncoder().encode(CaptureFraming(zoom: settings.zoom, shape: settings.shape))
        try framing.write(to: staging.appendingPathComponent("framing.json"))
        try manager.moveItem(at: staging, to: destination)
        return SavedCapture(directory: destination, image: destination.appendingPathComponent(imageName),
                            raw: dng == nil ? nil : destination.appendingPathComponent("original.dng"))
    }

    static func list() -> [SavedCapture] {
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey],
                                                        options: [.skipsHiddenFiles])) ?? []
        return folders.sorted {
            let a = (try? $0.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let b = (try? $1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            return a > b
        }.compactMap { directory in
            let variants = ["photo.jpg", "photo.heic"].map { directory.appendingPathComponent($0) }
            guard let image = variants.first(where: { manager.fileExists(atPath: $0.path) }) else { return nil }
            let raw = directory.appendingPathComponent("original.dng")
            return SavedCapture(directory: directory, image: image,
                                raw: manager.fileExists(atPath: raw.path) ? raw : nil)
        }
    }

    static func export(_ saved: SavedCapture, completion: @escaping (Bool) -> Void) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else { completion(false); return }
            PHPhotoLibrary.shared().performChanges {
                PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: saved.image, options: nil)
                if let raw = saved.raw {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, fileURL: raw, options: nil)
                }
            } completionHandler: { success, _ in completion(success) }
        }
    }
}
