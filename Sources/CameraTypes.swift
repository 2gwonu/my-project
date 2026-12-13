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
    var finderCalibration = true
    var zebra = false
    var peaking = false
}

/// 取景对齐成片的亮度曲线。每拍一张 RAW，比较按快门那一刻的取景帧和成片
/// （都在套滤镜之前）的亮度分位数，学一条单调曲线，与历史加权平均。
/// x、y 都是 sRGB 编码亮度，17 个点均匀分布在 0…1。
struct FinderCurve: Codable, Equatable {
    static let knotCount = 17
    static let quantiles: [Float] = [0.02, 0.05, 0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9, 0.95, 0.98]
    /// 单次和累计偏离直线的上限（编码亮度），防止一次异常拍摄把取景带偏
    static let limit: Float = 0.12

    var knots: [Float] = (0..<knotCount).map { Float($0) / Float(knotCount - 1) }
    var count = 0

    func value(at x: Float) -> Float {
        let t = min(max(x, 0), 1) * Float(Self.knotCount - 1)
        let i = min(Int(t), Self.knotCount - 2)
        return knots[i] + (knots[i + 1] - knots[i]) * (t - Float(i))
    }

    /// preview、photo：两张图同样分位数（`quantiles`）上的编码亮度。
    /// 曝光明显变过（中位数差太多）时不学，返回 false。
    @discardableResult
    mutating func learn(preview: [Float], photo: [Float]) -> Bool {
        guard preview.count == Self.quantiles.count, photo.count == preview.count,
              (preview + photo).allSatisfy({ $0.isFinite }) else { return false }
        let middle = Self.quantiles.count / 2
        guard preview[middle] > 0.03, photo[middle] > 0.03,
              abs(preview[middle] - photo[middle]) < 0.25 else { return false }
        // 合并过近的点，限制单次幅度并保证单调
        var xs: [Float] = [0], ys: [Float] = [0]
        for (x, y) in zip(preview, photo) where x > 0.005 && x < 0.995 {
            let clamped = min(max(y, x - Self.limit), x + Self.limit)
            if let last = xs.last, x - last < 0.01 {
                if xs.count > 1 { ys[ys.count - 1] = max(ys[ys.count - 2], (ys[ys.count - 1] + clamped) / 2) }
                continue
            }
            xs.append(x)
            ys.append(max(clamped, ys[ys.count - 1]))
        }
        guard xs.count >= 4 else { return false }
        // 最亮分位数以上按剩余空间线性接到白点
        xs.append(1)
        ys.append(1)
        for i in stride(from: ys.count - 2, through: 0, by: -1) { ys[i] = min(ys[i], ys[i + 1]) }
        func fresh(_ x: Float) -> Float {
            let j = max(1, min(xs.count - 1, xs.firstIndex { $0 >= x } ?? xs.count - 1))
            let span = xs[j] - xs[j - 1]
            return span > 0 ? ys[j - 1] + (ys[j] - ys[j - 1]) * (x - xs[j - 1]) / span : ys[j]
        }
        // 分位数覆盖不到的暗部和亮部，这张照片不提供信息，少改
        let covered = (xs[1], xs[xs.count - 2])
        let weight: Float = count == 0 ? 0.6 : 0.4
        var next = knots
        for i in 0..<Self.knotCount {
            let x = Float(i) / Float(Self.knotCount - 1)
            let inside: Float = x >= covered.0 - 0.03 && x <= covered.1 + 0.03 ? 1 : 0.3
            let value = knots[i] + (fresh(x) - knots[i]) * weight * inside
            next[i] = min(max(value, x - Self.limit), x + Self.limit)
        }
        next[0] = max(0, min(next[0], 0.02))
        next[Self.knotCount - 1] = 1
        for i in 1..<Self.knotCount { next[i] = max(next[i], next[i - 1]) }
        knots = next
        count += 1
        return true
    }
}

/// 每颗镜头一条取景曲线，存在本机设置里。
struct FinderCalibration {
    private static let key = "finderCalibration.v1"
    private(set) var curves: [String: FinderCurve] = [:]

    static func load() -> FinderCalibration {
        var store = FinderCalibration()
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: FinderCurve].self, from: data) {
            store.curves = decoded
        }
        return store
    }

    func curve(_ key: String) -> FinderCurve? { curves[key] }

    mutating func learn(_ key: String, preview: [Float], photo: [Float]) {
        var curve = curves[key] ?? FinderCurve()
        guard curve.learn(preview: preview, photo: photo) else { return }
        curves[key] = curve
        if let data = try? JSONEncoder().encode(curves) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    mutating func reset() {
        curves = [:]
        UserDefaults.standard.removeObject(forKey: Self.key)
    }
}
