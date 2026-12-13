import AVFoundation
import CoreGraphics
import Foundation

enum CameraError: LocalizedError {
    case noCamera, denied, notReady, interrupted, captureTimeout, busy, invalidLUT, decode, encode, save, lens, proRAW
    var errorDescription: String? {
        switch self {
        case .noCamera: return "此设备无法启动相机。"
        case .denied: return "请在系统设置中允许使用相机。"
        case .notReady: return "相机尚未就绪，请稍候再拍。"
        case .interrupted: return "相机已暂停，请等待恢复后再拍。"
        case .captureTimeout: return "相机未返回照片，正在恢复。请稍后重拍。"
        case .busy: return "正在切换镜头或处理照片，请稍候。"
        case .invalidLUT: return "需要有效的 2–64 阶三维 .cube 文件。"
        case .decode: return "无法解码 RAW。"
        case .encode: return "无法编码照片。"
        case .save: return "无法写入系统相册，原文件已保存在 App 内。"
        case .lens: return "无法切换到这颗镜头。"
        case .proRAW: return "当前镜头或格式不支持 48MP Apple ProRAW。"
        }
    }
}

#if os(iOS)
enum Lens: String, CaseIterable, Identifiable {
    case ultra, wide, crop, tele, front
    var id: String { rawValue }
    var title: String {
        switch self {
        case .ultra: return "0.5×"
        case .wide: return "1×"
        case .crop: return "2×"
        case .tele: return "3×"
        case .front: return "前置"
        }
    }

    var position: AVCaptureDevice.Position { self == .front ? .front : .back }
    var kind: AVCaptureDevice.DeviceType {
        switch self {
        case .ultra: return .builtInUltraWideCamera
        case .tele: return .builtInTelephotoCamera
        default: return .builtInWideAngleCamera
        }
    }
}

#endif

enum MeterMode: Equatable {
    case continuous, spot(CGPoint), locked, manual(iso: Float, seconds: Double)
}

enum WhiteBalance: Equatable {
    case automatic, locked, manual(Float, Float)
}

enum FrameShape: String, CaseIterable, Identifiable, Codable {
    case native = "4:3", square = "1:1", wide = "16:9", classic = "3:2"
    var id: String { rawValue }
    var ratio: CGFloat {
        switch self {
        case .native: return 3 / 4
        case .square: return 1
        case .wide: return 9 / 16
        case .classic: return 2 / 3
        }
    }

    func rect(in extent: CGRect, zoom: CGFloat) -> CGRect {
        let ratio = extent.width > extent.height ? 1 / self.ratio : self.ratio
        let height = min(extent.height, extent.width / ratio) / max(1, zoom)
        let width = height * ratio
        return CGRect(x: (extent.midX - width / 2).rounded(.up),
                      y: (extent.midY - height / 2).rounded(.up),
                      width: max(1, width.rounded(.down)), height: max(1, height.rounded(.down)))
            .intersection(extent)
    }
}

struct HighlightMeter {
    private(set) var reserve: Float = 0
    private var filtered: Float = 0

    mutating func update(brightFraction: Float, clippingFraction: Float,
                         middleFraction: Float = 0, meteredEV100: Float = 12,
                         observedClipping: Float = 0, observedBright: Float = 0,
                         appliedReserve: Float = 0) -> Bool {
        guard brightFraction.isFinite, clippingFraction.isFinite else { return false }
        // Require a broad bright region before trading subject exposure for highlights.
        let area = min(1, max(0, (brightFraction - 0.18) / 0.32))
        let clipping = min(1, max(0, (clippingFraction - 0.015) / 0.20))
        // At low measured light levels, avoid rendering a mostly lifted frame
        // as bright as daylight. Do not reduce exposure for an already dark frame.
        let dim = min(1, max(0, (9 - meteredEV100) / 3))
        let lifted = min(1, max(0, (middleFraction - 0.32) / 0.42))
        // Even a small window can clip before the whole image becomes high-key.
        // A lone light source below 2% of the frame gets no vote.
        let window = min(1, max(0, (clippingFraction - 0.02) / 0.10))
        let base = max(0.65 * area * clipping, 0.50 * window, 0.60 * dim * lifted)
        // The estimate is useful for holding exposure, but a region that is
        // still white in the actual frame needs additional hardware headroom.
        let persistent = observedClipping >= 0.06
        let hold = clippingFraction >= 0.04 && observedBright >= 0.04
        let feedback = persistent ? appliedReserve + 0.5 : (hold ? appliedReserve : 0)
        let target = max(base, min(1.25, feedback))
        filtered += (target - filtered) * (target > filtered ? 0.27 : 0.13)
        let step = (filtered * 8).rounded() / 8
        guard abs(filtered - reserve) >= 0.10 || (step == 0 && reserve != 0) else { return false }
        reserve = step
        return true
    }
}

struct RenderSettings {
    var look = Look()
    var shape = FrameShape.native
    var zoom: CGFloat = 1
    var whiteBalance = WhiteBalance.automatic
    var developmentEV: Float = 0
    var jpeg = true
    var keepRAW = true
    var quality = 0.95
    var histogram = false
    var zebra = false
    var peaking = false
}
