import CoreImage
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
        // 2026-12-11 试过默认关（键 "brightAreaProtect"），你实拍两次说“整张比眼睛亮”，改回默认开；
        // 换新键，让之前的试验状态不留下来，见 README“亮处保护”
        static let highlightProtect = "brightAreaProtectOn"
        static let zebra = "zebra"
        static let showLevel = "showLevel"
        static let averageMB = "averagePhotoMB"
        static let nativeFilm = "nativeFilm"
        static let raw9 = "useRAW9"
        static let aspect = "frameAspect"
        static let selfTimer = "selfTimer"
        static let saveLocation = "saveLocation"
        static let autoMacro = "autoMacro"
        static let mirrorFront = "mirrorFront"
        static let focusPeaking = "focusPeaking"
        static let skinDeYellow = "skinDeYellow"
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
    /// 亮处保护：拍摄时少曝保住亮处 + 冲洗时为亮处把整张压暗（默认开；关 = 整张按中间调来，亮处更容易变白）
    @Published var highlightProtect: Bool { didSet { d.set(highlightProtect, forKey: K.highlightProtect) } }
    /// 原片肤色去黄（东亚观察者偏好不偏黄的肤色，见 README“肤色去黄”；默认开）
    @Published var skinDeYellow: Bool { didSet { d.set(skinDeYellow, forKey: K.skinDeYellow) } }
    /// 取景框斑马纹（过曝警告）
    @Published var zebra: Bool { didSet { d.set(zebra, forKey: K.zebra) } }
    @Published var showLevel: Bool { didSet { d.set(showLevel, forKey: K.showLevel) } }
    /// 最近拍摄的照片平均每张占用（MB，含 DNG），0 = 还没拍过
    @Published var averagePhotoMB: Double { didSet { d.set(averagePhotoMB, forKey: K.averageMB) } }
    /// 胶片风格用“原生算法”（胶片曲线直接作用在 RAW 场景数据上）；关闭 = 经典算法（先冲成照片再套 LUT）
    @Published var nativeFilm: Bool { didSet { d.set(nativeFilm, forKey: K.nativeFilm) } }
    /// 苹果 RAW 9 解码器（只有系统提供时才生效）
    @Published var useRAW9: Bool { didSet { d.set(useRAW9, forKey: K.raw9) } }
    /// 画幅（4:3 = 传感器原生，其他比例从中心裁切）
    @Published var aspect: FrameAspect { didSet { d.set(aspect.rawValue, forKey: K.aspect) } }
    /// 定时自拍（秒，0 = 关）
    @Published var selfTimer: Int { didSet { d.set(selfTimer, forKey: K.selfTimer) } }
    /// 照片写入拍摄地点（默认关，打开时才申请定位权限）
    @Published var saveLocation: Bool { didSet { d.set(saveLocation, forKey: K.saveLocation) } }
    /// 太近对不上焦时自动切到超广角微距
    @Published var autoMacro: Bool { didSet { d.set(autoMacro, forKey: K.autoMacro) } }
    /// 前置摄像头镜像（取景框和照片一起，像照镜子）；关闭 = 都不镜像（别人看到的样子）
    @Published var mirrorFront: Bool { didSet { d.set(mirrorFront, forKey: K.mirrorFront) } }
    /// 手动对焦时显示峰值对焦
    @Published var focusPeaking: Bool { didSet { d.set(focusPeaking, forKey: K.focusPeaking) } }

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
            K.raw9: false,
            K.aspect: FrameAspect.r4x3.rawValue,
            K.selfTimer: 0,
            K.saveLocation: false,
            K.autoMacro: true,
            K.mirrorFront: true,
            K.focusPeaking: true,
            K.skinDeYellow: true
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
        aspect = FrameAspect(rawValue: d.string(forKey: K.aspect) ?? "") ?? .r4x3
        selfTimer = d.integer(forKey: K.selfTimer)
        saveLocation = d.bool(forKey: K.saveLocation)
        autoMacro = d.bool(forKey: K.autoMacro)
        mirrorFront = d.bool(forKey: K.mirrorFront)
        focusPeaking = d.bool(forKey: K.focusPeaking)
        skinDeYellow = d.bool(forKey: K.skinDeYellow)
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
                           useRAW9: useRAW9,
                           protectBrightAreas: highlightProtect,
                           aspect: aspect)
    }
}

/// 画幅：成片从传感器的 4:3 中心裁出这个比例（横拍竖拍都一样，长边仍是长边）。只裁切，不缩放。
enum FrameAspect: String, CaseIterable, Identifiable, Sendable {
    case r4x3 = "4:3"
    case r3x2 = "3:2"
    case r16x9 = "16:9"
    case r1x1 = "1:1"

    var id: String { rawValue }

    /// 长边 / 短边
    var ratio: CGFloat {
        switch self {
        case .r4x3: return 4.0 / 3.0
        case .r3x2: return 3.0 / 2.0
        case .r16x9: return 16.0 / 9.0
        case .r1x1: return 1
        }
    }

    var next: FrameAspect {
        let all = FrameAspect.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    /// 在 size 里居中裁出这个比例的矩形（长边方向不变）
    func rect(in size: CGSize) -> CGRect {
        let w = size.width, h = size.height
        guard w > 0, h > 0 else { return .zero }
        let long = max(w, h), short = min(w, h)
        let current = long / short
        var newLong = long, newShort = short
        if abs(current - ratio) < 0.005 { return CGRect(origin: .zero, size: size) }
        if ratio > current { newShort = long / ratio } else { newLong = short * ratio }
        let nw = w >= h ? newLong : newShort
        let nh = w >= h ? newShort : newLong
        return CGRect(x: (w - nw) / 2, y: (h - nh) / 2, width: nw, height: nh)
    }

    /// 裁切一张图（结果原点在 0,0）
    func crop(_ image: CIImage) -> CIImage {
        let e = image.extent
        let r = rect(in: e.size)
        guard r.size != e.size else { return image }
        let rr = CGRect(x: (e.minX + r.minX).rounded(), y: (e.minY + r.minY).rounded(),
                        width: r.width.rounded(), height: r.height.rounded())
        return image.cropped(to: rr).transformed(by: CGAffineTransform(translationX: -rr.minX, y: -rr.minY))
    }
}
