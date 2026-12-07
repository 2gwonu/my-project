import AVFoundation
import Foundation

/// 白平衡预设（固定色温，锁定在相机上：取景和 RAW 的“拍摄时白平衡”都用它，App 不再自动校正）
enum WBPreset: String, CaseIterable, Identifiable {
    case daylight, cloudy, shade, tungsten, fluorescent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .daylight: return "日光"
        case .cloudy: return "阴天"
        case .shade: return "阴影"
        case .tungsten: return "白炽灯"
        case .fluorescent: return "荧光灯"
        }
    }

    var icon: String {
        switch self {
        case .daylight: return "sun.max.fill"
        case .cloudy: return "cloud.fill"
        case .shade: return "building.2.fill"
        case .tungsten: return "lightbulb.fill"
        case .fluorescent: return "light.max"
        }
    }

    var kelvin: Float {
        switch self {
        case .daylight: return 5500
        case .cloudy: return 6500
        case .shade: return 7500
        case .tungsten: return 3200
        case .fluorescent: return 4000
        }
    }
}

/// 界面上的白平衡选择
enum WBChoice: Equatable {
    /// 系统自动白平衡 + 本 App 自己的去偏色（强度在设置里，默认 70%）
    case auto
    /// 锁定当前白平衡（连同当时 App 的去偏色量一起锁住，换镜头也保持）
    case locked
    /// 固定色温预设
    case preset(WBPreset)
    /// 手动色温 / 色调
    case manual
}

/// 相机硬件上的白平衡设置（只改变白平衡增益，RAW 像素本身不受影响，只是 DNG 里记录的“拍摄时白平衡”不同）
enum DeviceWhiteBalance: Equatable {
    case auto
    case lockCurrent
    case kelvin(temperature: Float, tint: Float)
}

extension AVCaptureDevice {
    /// 色温/色调 → 设备增益。先归一化（最小的通道 = 1，保持比例），再限制在设备允许的范围内。
    func clampedGains(temperature: Float, tint: Float) -> AVCaptureDevice.WhiteBalanceGains {
        let tt = AVCaptureDevice.WhiteBalanceTemperatureAndTintValues(temperature: temperature, tint: tint)
        return clamped(deviceWhiteBalanceGains(for: tt))
    }

    func clamped(_ gains: AVCaptureDevice.WhiteBalanceGains) -> AVCaptureDevice.WhiteBalanceGains {
        var g = gains
        let lo = min(g.redGain, g.greenGain, g.blueGain)
        if lo > 0 && lo.isFinite {
            g.redGain /= lo
            g.greenGain /= lo
            g.blueGain /= lo
        }
        let hi = maxWhiteBalanceGain
        g.redGain = min(max(g.redGain, 1), hi)
        g.greenGain = min(max(g.greenGain, 1), hi)
        g.blueGain = min(max(g.blueGain, 1), hi)
        return g
    }

    /// 当前白平衡增益对应的色温 / 色调（系统测得的光源）
    var currentTemperatureAndTint: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues {
        temperatureAndTintValues(for: clamped(deviceWhiteBalanceGains))
    }
}
