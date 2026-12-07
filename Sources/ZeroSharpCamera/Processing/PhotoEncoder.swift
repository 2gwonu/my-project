import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum OutputFileFormat: String, CaseIterable, Identifiable, Codable {
    case jpeg
    case heic

    var id: String { rawValue }
    var title: String { self == .jpeg ? "JPEG" : "HEIC" }
    var uti: String { self == .jpeg ? UTType.jpeg.identifier : UTType.heic.identifier }
}

/// 把 8 位 SDR 图像编码为 JPEG / HEIC。
/// 只写入一张普通图像：不写 HDR 增益图、不写任何辅助图（auxiliary data），
/// 也不复制 Apple 的 MakerNote（里面有让系统按 HDR 显示的标记），更不写 GPS。
enum PhotoEncoder {
    static func encode(_ image: CGImage, format: OutputFileFormat, quality: Float,
                       gamut: OutputGamut, sourceProperties: [String: Any]?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, format.uti as CFString, 1, nil) else {
            return nil
        }

        var props: [String: Any] = [
            kCGImagePropertyOrientation as String: 1,
            kCGImageDestinationLossyCompressionQuality as String: quality
        ]

        if let src = sourceProperties {
            if var exif = src[kCGImagePropertyExifDictionary as String] as? [String: Any] {
                exif[kCGImagePropertyExifPixelXDimension as String] = image.width
                exif[kCGImagePropertyExifPixelYDimension as String] = image.height
                exif[kCGImagePropertyExifColorSpace as String] = gamut == .sRGB ? 1 : 65535
                props[kCGImagePropertyExifDictionary as String] = exif
            }
            if let aux = src[kCGImagePropertyExifAuxDictionary as String] as? [String: Any] {
                props[kCGImagePropertyExifAuxDictionary as String] = aux
            }
            var tiff = (src[kCGImagePropertyTIFFDictionary as String] as? [String: Any]) ?? [:]
            tiff[kCGImagePropertyTIFFOrientation as String] = 1
            tiff[kCGImagePropertyTIFFSoftware as String] = "零锐化相机"
            props[kCGImagePropertyTIFFDictionary as String] = tiff
            // 故意不复制：GPS、MakerApple（含 HDR 标记）、DNG、RAW 字典
        } else {
            props[kCGImagePropertyTIFFDictionary as String] = [kCGImagePropertyTIFFSoftware as String: "零锐化相机"]
        }

        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
