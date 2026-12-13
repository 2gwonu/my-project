import AVFoundation
import CoreLocation
import Foundation
import ImageIO

struct PreviewCalibrationSample {
    let stats: ImageStats
    let exposureKey: Float?
    let exposure: MeteringSample
    let observedAt: TimeInterval
}

/// 拍摄那一刻的全部上下文：风格、曝光补偿、镜头、取景帧统计（用于自动校准）、保存设置。
struct CaptureContext {
    let capturedAt = Date()
    let look: LookParameters
    let styleID: String
    let styleName: String
    var biasEV: Float = 0
    let lens: LensKind
    /// 中心裁切倍数（连续变焦）
    let crop: CGFloat
    var calibrationSample: PreviewCalibrationSample? = nil
    var previewStats: ImageStats? { calibrationSample?.stats }
    var exposureKey: Float? { calibrationSample?.exposureKey }
    var settings: ProcessingSettings
    let isMonochrome: Bool
    /// 拍摄地点（设置里打开“记录拍摄地点”且有可靠定位时才有）
    let location: CLLocation?
    /// 色卡校准模式下拍的（只学颜色，不动亮度曲线和暗处曝光表）
    var chartCalibration: Bool = false
}

struct CapturedRAW {
    let dng: Data
    let context: CaptureContext
    /// 这一张拍摄时光学防抖的实际状态（系统报告的，设置页“上一张照片”里显示）
    var lensStabilization: String = "没请求"
}

enum CaptureError: LocalizedError {
    case rawUnavailable
    case noData

    var errorDescription: String? {
        switch self {
        case .rawUnavailable: return "当前镜头不支持 Bayer RAW。"
        case .noData: return "没有拿到 RAW 数据。"
        }
    }
}

final class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private var context: CaptureContext
    private let willCapture: () -> Void
    private let completion: (Result<CapturedRAW, Error>) -> Void
    /// 拍完后报告实际得到的 RAW 尺寸（用于判断 ProRAW 少处理模式是否拿到了 4800 万）
    var onRAWDimensions: ((CMVideoDimensions) -> Void)?
    private var dng: Data?
    private var captureError: Error?
    private var lensStabilization = "没请求（这颗镜头没有光学防抖，或是 ProRAW / 前置 / 曝光锁定）"

    init(context: CaptureContext,
         willCapture: @escaping () -> Void,
         completion: @escaping (Result<CapturedRAW, Error>) -> Void) {
        self.context = context
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error {
            captureError = error
            return
        }
        if photo.isRawPhoto, let data = photo.fileDataRepresentation() {
            dng = data
            if let sample = context.calibrationSample {
                let exif = photo.metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
                let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue
                let seconds = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
                if !sample.exposure.matches(iso: iso ?? 0, seconds: seconds ?? 0) ||
                    ProcessInfo.processInfo.systemUptime - sample.observedAt > 2 {
                    context.calibrationSample = nil
                }
            }
        }
        // 用“光学防抖包围曝光”拍的照片，系统会报告这一张光学防抖实际有没有工作
        if photo.bracketSettings != nil {
            switch photo.lensStabilizationStatus {
            case .active: lensStabilization = "生效"
            case .off: lensStabilization = "没开（系统没有启用）"
            case .outOfRange: lensStabilization = "晃动太大，超出防抖范围"
            case .unavailable: lensStabilization = "暂时不可用"
            case .unsupported: lensStabilization = "不支持"
            @unknown default: lensStabilization = "未知状态"
            }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if dng != nil { onRAWDimensions?(resolvedSettings.rawPhotoDimensions) }
        if let dng {
            completion(.success(CapturedRAW(dng: dng, context: context, lensStabilization: lensStabilization)))
        } else {
            completion(.failure(error ?? captureError ?? CaptureError.noData))
        }
    }
}
