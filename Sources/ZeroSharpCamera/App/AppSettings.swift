import Foundation
import SwiftUI

/// App 设置（自动保存到 UserDefaults）
@MainActor
final class AppSettings: ObservableObject {
    private enum K {
        static let fileFormat = "fileFormat"
        static let quality = "jpegQuality"
        static let saveDNG = "saveDNG"
        static let gamut = "outputGamut"
        static let lumaNR = "luminanceNR"
        static let colorNR = "colorNR"
        static let previewGrain = "previewGrain"
        static let calibration = "previewCalibration"
        static let histogram = "showHistogram"
        static let autoBrightness = "autoBrightness"
        static let proRAW48 = "proRAW48"
        static let wbStrength = "wbStrength"
        static let showGrid = "showGrid"
        static let highlightProtect = "highlightProtect"
        static let zebra = "zebra"
        static let showLevel = "showLevel"
        static let averageMB = "averagePhotoMB"
        static let nativeFilm = "nativeFilm"
        static let raw9 = "useRAW9"
    }

    private let d = UserDefaults.standard

    @Published var fileFormat: OutputFileFormat { didSet { d.set(fileFormat.rawValue, forKey: K.fileFormat) } }
    @Published var quality: Double { didSet { d.set(quality, forKey: K.quality) } }
    @Published var saveDNG: Bool { didSet { d.set(saveDNG, forKey: K.saveDNG) } }
    @Published var outputGamut: OutputGamut { didSet { d.set(outputGamut.rawValue, forKey: K.gamut) } }
    @Published var luminanceNR: Double { didSet { d.set(luminanceNR, forKey: K.lumaNR) } }
    @Published var colorNR: Double { didSet { d.set(colorNR, forKey: K.colorNR) } }
    @Published var previewGrain: Bool { didSet { d.set(previewGrain, forKey: K.previewGrain) } }
    @Published var previewCalibration: Bool { didSet { d.set(previewCalibration, forKey: K.calibration) } }
    @Published var showHistogram: Bool { didSet { d.set(showHistogram, forKey: K.histogram) } }
    @Published var autoBrightness: Bool { didSet { d.set(autoBrightness, forKey: K.autoBrightness) } }
    /// 主摄用 4800 万像素 Apple ProRAW（默认关：单帧 Bayer RAW，零处理）
    @Published var proRAW48: Bool { didSet { d.set(proRAW48, forKey: K.proRAW48) } }
    /// 自动白平衡校正强度（0 = 完全用拍摄时白平衡）
    @Published var wbStrength: Double { didSet { d.set(wbStrength, forKey: K.wbStrength) } }
    /// 取景框三分法网格线
    @Published var showGrid: Bool { didSet { d.set(showGrid, forKey: K.showGrid) } }
    /// 高光优先测光（拍摄时自动防过曝）
    @Published var highlightProtect: Bool { didSet { d.set(highlightProtect, forKey: K.highlightProtect) } }
    /// 取景框斑马纹（过曝警告）
    @Published var zebra: Bool { didSet { d.set(zebra, forKey: K.zebra) } }
    @Published var showLevel: Bool { didSet { d.set(showLevel, forKey: K.showLevel) } }
    /// 最近拍摄的照片平均每张占用（MB，含 DNG），0 = 还没拍过
    @Published var averagePhotoMB: Double { didSet { d.set(averagePhotoMB, forKey: K.averageMB) } }
    /// 胶片风格用“原生算法”（胶片曲线直接作用在 RAW 场景数据上）；关闭 = 经典算法（先冲成照片再套 LUT）
    @Published var nativeFilm: Bool { didSet { d.set(nativeFilm, forKey: K.nativeFilm) } }
    /// 苹果 RAW 9 解码器（只有系统提供时才生效）
    @Published var useRAW9: Bool { didSet { d.set(useRAW9, forKey: K.raw9) } }

    /// 存储方案（一键设置文件格式、压缩质量、是否存 DNG）
    enum StoragePreset: String, CaseIterable, Identifiable {
        case compact, standard, full
        var id: String { rawValue }
        var title: String {
            switch self {
            case .compact: return "省空间"
            case .standard: return "标准"
            case .full: return "完整（含 DNG）"
            }
        }
        /// 1200 万像素时每张大约多大（颗粒多、细节多时偏大）
        var estimate: String {
            switch self {
            case .compact: return "HEIC，每张约 2–4 MB。iPhone、微信都能直接看；Windows 电脑要装 HEIF 扩展才能打开。"
            case .standard: return "JPEG，每张约 4–7 MB。哪里都能打开。不存 DNG，不能“重新冲洗”。"
            case .full: return "JPEG + DNG 原片，每张约 30 MB（ProRAW 4800 万约 80 MB）。可以随时“重新冲洗”或用 Lightroom 后期。"
            }
        }
        var format: OutputFileFormat { self == .compact ? .heic : .jpeg }
        var quality: Double {
            switch self {
            case .compact: return 0.90
            case .standard: return 0.94
            case .full: return 0.96
            }
        }
        var saveDNG: Bool { self == .full }
    }

    /// 当前设置对应的方案；手动改过格式/质量/DNG 时为 nil（自定义）
    var storagePreset: StoragePreset? {
        get {
            StoragePreset.allCases.first {
                $0.format == fileFormat && $0.saveDNG == saveDNG && abs($0.quality - quality) < 0.005
            }
        }
        set {
            guard let p = newValue else { return }
            fileFormat = p.format
            quality = p.quality
            saveDNG = p.saveDNG
        }
    }

    /// 记录一张照片的实际大小（字节），更新平均值
    func recordPhotoSize(bytes: Int) {
        let mb = Double(bytes) / 1_000_000
        averagePhotoMB = averagePhotoMB <= 0 ? mb : averagePhotoMB * 0.8 + mb * 0.2
    }

    init() {
        d.register(defaults: [
            K.fileFormat: OutputFileFormat.jpeg.rawValue,
            K.quality: 0.94,      // “标准”方案：颗粒和细微纹理基本不被 JPEG 抹平，文件也不会太大
            K.saveDNG: false,     // 默认不存 DNG（每张约 25 MB）；需要后期 / 重新冲洗时在设置里选“完整”
            K.gamut: OutputGamut.sRGB.rawValue,
            K.lumaNR: 0.03,      // 亮度降噪极轻：保留传感器自然颗粒和纹理（降噪会抹掉质感）
            K.colorNR: 0.5,      // 色彩降噪适中，去掉彩色噪点
            K.previewGrain: true,
            K.calibration: true,
            K.histogram: true,
            K.autoBrightness: true,
            K.proRAW48: false,
            K.wbStrength: 0.7,
            K.showGrid: false,
            K.highlightProtect: true,
            K.zebra: false,
            K.showLevel: true,
            K.averageMB: 0.0,
            K.nativeFilm: true,
            K.raw9: false
        ])
        fileFormat = OutputFileFormat(rawValue: d.string(forKey: K.fileFormat) ?? "") ?? .jpeg
        quality = d.double(forKey: K.quality)
        saveDNG = d.bool(forKey: K.saveDNG)
        outputGamut = OutputGamut(rawValue: d.string(forKey: K.gamut) ?? "") ?? .sRGB
        luminanceNR = d.double(forKey: K.lumaNR)
        colorNR = d.double(forKey: K.colorNR)
        previewGrain = d.bool(forKey: K.previewGrain)
        previewCalibration = d.bool(forKey: K.calibration)
        showHistogram = d.bool(forKey: K.histogram)
        autoBrightness = d.bool(forKey: K.autoBrightness)
        proRAW48 = d.bool(forKey: K.proRAW48)
        wbStrength = d.double(forKey: K.wbStrength)
        showGrid = d.bool(forKey: K.showGrid)
        highlightProtect = d.bool(forKey: K.highlightProtect)
        zebra = d.bool(forKey: K.zebra)
        showLevel = d.bool(forKey: K.showLevel)
        averagePhotoMB = d.double(forKey: K.averageMB)
        nativeFilm = d.bool(forKey: K.nativeFilm)
        useRAW9 = d.bool(forKey: K.raw9)
    }

    var processing: ProcessingSettings {
        ProcessingSettings(fileFormat: fileFormat,
                           quality: Float(quality),
                           saveDNG: saveDNG,
                           outputGamut: outputGamut,
                           luminanceNR: Float(luminanceNR),
                           colorNR: Float(colorNR),
                           autoBrightness: autoBrightness,
                           wbStrength: Float(wbStrength),
                           useRAW9: useRAW9)
    }
}
