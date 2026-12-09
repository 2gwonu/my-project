import AVFoundation
import CoreLocation
import Foundation

/// 拍摄那一刻的全部上下文：风格、曝光补偿、镜头、取景帧统计（用于自动校准）、保存设置。
struct CaptureContext {
    let look: LookParameters
    let styleID: String
    let styleName: String
    let biasEV: Float
    let lens: LensKind
    /// 中心裁切倍数（连续变焦）
    let crop: CGFloat
    let previewStats: ImageStats?
    /// 按快门那一刻的光线档位（取景框暗处曝光修正用）
    let exposureKey: Float?
    let settings: ProcessingSettings
    let isMonochrome: Bool
    /// 拍摄地点（设置里打开“记录拍摄地点”且有可靠定位时才有）
    let location: CLLocation?
    /// 色卡校准模式下拍的（只学颜色，不动亮度曲线和暗处曝光表）
    var chartCalibration: Bool = false
}

struct CapturedRAW {
    let dng: Data
    let context: CaptureContext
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
    private let context: CaptureContext
    private let willCapture: () -> Void
    private let completion: (Result<CapturedRAW, Error>) -> Void
    /// 拍完后报告实际得到的 RAW 尺寸（用于判断 ProRAW 少处理模式是否拿到了 4800 万）
    var onRAWDimensions: ((CMVideoDimensions) -> Void)?
    private var dng: Data?
    private var captureError: Error?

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
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
                     error: Error?) {
        if dng != nil { onRAWDimensions?(resolvedSettings.rawPhotoDimensions) }
        if let dng {
            completion(.success(CapturedRAW(dng: dng, context: context)))
        } else {
            completion(.failure(error ?? captureError ?? CaptureError.noData))
        }
    }
}
