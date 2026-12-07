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

    init() {
        d.register(defaults: [
            K.fileFormat: OutputFileFormat.jpeg.rawValue,
            K.quality: 0.92,
            K.saveDNG: true,
            K.gamut: OutputGamut.sRGB.rawValue,
            K.lumaNR: 0.08,      // 亮度降噪很轻，保留自然颗粒
            K.colorNR: 0.5,      // 色彩降噪适中，去掉彩色噪点
            K.previewGrain: true,
            K.calibration: true,
            K.histogram: true,
            K.autoBrightness: true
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
    }

    var processing: ProcessingSettings {
        ProcessingSettings(fileFormat: fileFormat,
                           quality: Float(quality),
                           saveDNG: saveDNG,
                           outputGamut: outputGamut,
                           luminanceNR: Float(luminanceNR),
                           colorNR: Float(colorNR),
                           autoBrightness: autoBrightness)
    }
}
