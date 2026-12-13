import Foundation

/// 相机会话在同一串行队列上发布，取景和快门共享。
struct CameraMetering: Equatable, Sendable {
    enum Mode: Equatable, Sendable {
        case continuous, spot, locked, manual
    }

    let lens: LensKind
    let mode: Mode
    let userEV: Float
    let reserve: Float
    let protect: Bool
    let learnsCalibration: Bool
    let generation: Int

    init(lens: LensKind, mode: Mode, userEV: Float, reserve: Float, protect: Bool,
         generation: Int = 0) {
        self.lens = lens.physical
        self.mode = mode
        self.userEV = userEV
        self.generation = generation
        self.reserve = mode == .continuous || mode == .locked ? min(reserve, 0) : 0
        self.protect = mode == .continuous && protect
        learnsCalibration = mode == .continuous
    }
}

/// 只接受带有该帧实际曝光参数的统计。曝光过渡中的帧仍可供取景显示。
struct MeteringSample: Sendable {
    let iso: Float
    let seconds: Double
    var deviceTime: Double? = nil

    func follows(_ minimum: Double?) -> Bool {
        guard let minimum else { return true }
        guard let deviceTime, deviceTime.isFinite else { return false }
        return deviceTime >= minimum
    }

    func matches(iso currentISO: Float, seconds currentSeconds: Double) -> Bool {
        guard iso.isFinite, iso > 0, seconds.isFinite, seconds > 0,
              currentISO.isFinite, currentISO > 0, currentSeconds.isFinite, currentSeconds > 0
        else { return false }
        return abs(log2(Double(iso) / Double(currentISO))) <= 0.12
            && abs(log2(seconds / currentSeconds)) <= 0.12
    }
}
