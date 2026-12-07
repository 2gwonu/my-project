import AVFoundation
import CoreGraphics

enum LensKind: String, CaseIterable, Identifiable, Codable {
    case ultraWide
    case wide
    case wide2x
    case tele

    var id: String { rawValue }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .ultraWide: return .builtInUltraWideCamera
        case .wide, .wide2x: return .builtInWideAngleCamera
        case .tele: return .builtInTelephotoCamera
        }
    }

    /// 2x = 主摄中心裁切
    var cropFactor: CGFloat { self == .wide2x ? 2 : 1 }

    /// 同一颗物理镜头共用一条取景校准曲线
    var physical: LensKind { self == .wide2x ? .wide : self }

    var calibrationKey: String { physical.rawValue }

    var order: Int {
        switch self {
        case .ultraWide: return 0
        case .wide: return 1
        case .wide2x: return 2
        case .tele: return 3
        }
    }
}

struct LensOption: Identifiable, Hashable {
    let kind: LensKind
    let label: String
    /// 相对主摄的倍率（0.5 / 1 / 2 / 3 或 5）
    let zoom: CGFloat
    var id: String { kind.rawValue }
}
