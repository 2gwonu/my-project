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

    init() {
        d.register(defaults: [
            K.fileFormat: OutputFileFormat.jpeg.rawValue,
            K.quality: 0.96,      // 高质量压缩：颗粒和细微纹理不被 JPEG 抹平
            K.saveDNG: true,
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
            K.zebra: false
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
    }

    var processing: ProcessingSettings {
        ProcessingSettings(fileFormat: fileFormat,
                           quality: Float(quality),
                           saveDNG: saveDNG,
                           outputGamut: outputGamut,
                           luminanceNR: Float(luminanceNR),
                           colorNR: Float(colorNR),
                           autoBrightness: autoBrightness,
                           wbStrength: Float(wbStrength))
    }
}
