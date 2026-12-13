import CoreImage
import QuartzCore
import Foundation
import ImageIO

struct ProcessingSettings: Equatable {
    var fileFormat: OutputFileFormat = .jpeg
    var quality: Float = 0.94
    var saveDNG = false
    var outputGamut: OutputGamut = .sRGB
    var luminanceNR: Float = 0.03
    var colorNR: Float = 0.5
    var autoBrightness = true
    /// 仅用于本机连续测光拍摄及其重新冲洗。
    var cameraMetered = false
    /// EV 已由设备曝光执行。旧记录和导入的 RAW 继续使用原冲洗规则。
    var hardwareExposure = false
    var wbStrength: Float = 0.7      // 自动白平衡校正强度（0 = 完全用拍摄时白平衡）
    /// 固定的白平衡校正增益（锁定 / 预设 / 手动 / 重新冲洗时沿用原片的校正）；nil = 根据这张照片自动计算
    var wbFixed: SIMD3<Float>? = nil
    /// 固定的 RAW 白平衡（色温 K, 色调）；重新冲洗时沿用原片的值。nil = 用 DNG 的拍摄时白平衡（自动模式下再求解）
    var wbNeutral: SIMD2<Float>? = nil
    /// 使用苹果 RAW 9 解码器（iOS 27 起才有，系统默认不启用，需要 App 主动选择）
    var useRAW9 = false
    /// 拍摄时故意少曝的量（EV，≤ 0：高光保护 + 宽容度预留）；自动亮度判断“暗场景”时先加回来
    var captureOffset: Float = 0
    /// 亮处保护（自动亮度为窗户、灯、天空等亮处把整张照片压暗）。默认开，见 AutoExposure.compute
    var protectBrightAreas = true
    /// 画幅（成片最后一步从中心裁切；自动亮度、白平衡、取景校准统计使用选定画幅，和取景框一致）
    var aspect: FrameAspect = .r4x3
    /// 左右镜像（前置摄像头打开“镜像”时，和取景框一致）。只翻转成片，DNG 原片保持真实方向
    var mirror = false
}

/// 记录最近一次冲洗实际用到的 RAW 解码器版本，设置页里显示
enum RAWDecoderInfo {
    private static let currentKey = "rawDecoder.current"
    private static let supportedKey = "rawDecoder.supported"

    static var current: String? { UserDefaults.standard.string(forKey: currentKey) }
    static var supported: [String] { UserDefaults.standard.stringArray(forKey: supportedKey) ?? [] }
    /// 这台手机（这个系统版本）对 iPhone 的 DNG 是否提供 RAW 9
    static var raw9Available: Bool { supported.contains { $0.hasPrefix("9") } }

    static func record(_ raw: CIRAWFilter) {
        let d = UserDefaults.standard
        d.set(raw.decoderVersion.rawValue, forKey: currentKey)
        d.set(raw.supportedDecoderVersions.map(\.rawValue), forKey: supportedKey)
    }

    /// "8" → "8"，"8.dng" → "8（DNG）"
    static func describe(_ v: String) -> String {
        let lower = v.lowercased()
        if lower.hasSuffix(".dng") { return String(v.dropLast(4)) + "（DNG）" }
        return v
    }
}

struct DevelopResult {
    let encoded: Data?
    let uti: String
    let image: CGImage
    let thumbnail: CGImage?
    let stats: ImageStats?
    /// 实际用到的白平衡校正增益（记录下来，重新冲洗时保持一致）
    let wbGains: SIMD3<Float>
    /// 实际用到的 RAW 白平衡（色温 K, 色调）；nil = 用的是 DNG 的拍摄时白平衡
    let wbNeutral: SIMD2<Float>?
    /// 这次冲洗各步骤的耗时和关键参数（设置页显示，排查“有时很慢 / 很暗”用）
    var report: DevelopReport = DevelopReport()
}

/// 一次冲洗的耗时（毫秒）和关键参数
struct DevelopReport {
    var statsMS = 0        // 草稿小图：自动亮度、自动白平衡
    var decodeMS = 0       // 全尺寸 RAW 解码（有少曝解码时是两份）
    var renderMS = 0       // 处理链 + 渲染成 8 位成片
    var extraMS = 0        // 取景校准统计 + 缩略图
    var encodeMS = 0       // 编码 JPEG / HEIC
    var headroom = false   // 是否多解码了一份少曝的数据（画面有快到顶的亮处）
    var iso: Float?
    var shutter: Float?    // 秒
    var ev100: Float?
    var autoEV: Float = 0  // 冲洗时的提亮量（档）
    var chromaSigma: Float = 0
}

enum DevelopError: LocalizedError {
    case cannotOpenRAW
    case renderFailed
    case encodeFailed

    var errorDescription: String? {
        switch self {
        case .cannotOpenRAW: return "无法解码 RAW 数据。"
        case .renderFailed: return "图像渲染失败（可能是内存不足）。"
        case .encodeFailed: return "照片编码失败。"
        }
    }
}

/// RAW 冲洗：CIRAWFilter 解码（零锐化、零局部色调映射、强制 SDR）→ 自动亮度 → 共用处理链 → 8 位编码。
final class RAWDeveloper {
    private let context = GPU.makeContext(cacheIntermediates: false)
    private let pipeline = ImagePipeline()

    /// 成片多解码一份少曝几档（EV）的数据，用在快到解码器上限的地方。
    /// 原因（CI 测试 decoded_hue_ramps 实测）：苹果解码器在 exposure = 0 时把输出的每个颜色通道截在 1.0，
    /// 而传感器在这之上还有余量——亮肤色的 R 在传感器只到 0.62 时就被截住，之后颜色往黄偏；
    /// 橙、红在传感器只到 0.35–0.49 时就被截住，红车的高光因此变粉。少曝 2 档解码再乘 4，被截的地方恢复成真实数值。
    /// 为什么不整张都用少曝解码：苹果解码器的饱和度随亮度变（CI 色卡逐块比较：整张少曝 2 档解码后蓝色块彩度 +8%，
    /// 三种光源的色卡平均色差 0.47→0.52、0.48→0.54、0.73→0.84），所以只在正常解码快到 1.0 的地方换过去，
    /// 其他地方和以前完全一样。
    static var headroomEV: Float = 2
    /// 正常解码的最大通道在这个范围内从“正常解码”平滑换成“少曝解码 × 2^headroomEV”
    static let headroomBlend = SIMD2<Float>(0.80, 0.95)
    /// 草稿小图最亮的通道低于这个值时不多解码（小图约 768 像素，长宽缩小约 5 倍，小亮点会被平均掉，所以比 0.80 留了余量）
    static let headroomSkipBelow: Float = 0.6

    /// 对 CIRAWFilter 做“几乎零处理”设置。每一项都先检查是否支持。
    static func configure(_ raw: CIRAWFilter, settings: ProcessingSettings) {
        // 解码器版本要最先设：换版本会把其他参数恢复成该版本的默认值。
        // RAW 9 用名字（rawValue 以 "9" 开头）在系统给出的列表里找，不直接引用 iOS 27 才有的符号；
        // 系统不提供时什么都不改，用系统默认的版本。
        if settings.useRAW9 {
            let current = raw.decoderVersion.rawValue.lowercased()
            let nine = raw.supportedDecoderVersions.filter { $0.rawValue.hasPrefix("9") }
            if let pick = nine.first(where: { $0.rawValue.lowercased().contains("dng") == current.contains("dng") }) ?? nine.first {
                raw.decoderVersion = pick
            }
        }
        if raw.isSharpnessSupported { raw.sharpnessAmount = 0 }          // 不锐化
        if raw.isDetailSupported { raw.detailAmount = 0 }                // 不做细节增强
        if raw.isLocalToneMapSupported { raw.localToneMapAmount = 0 }    // 不做局部色调映射
        if raw.isContrastSupported { raw.contrastAmount = 0 }            // 不做局部对比度（结构）
        raw.extendedDynamicRangeAmount = 0                               // 强制 SDR，不输出 EDR/HDR
        raw.boostAmount = 0                                              // 不用系统基础曲线：线性输出，曲线由我们自己做
        raw.baselineExposure = 0                                         // 传感器白点 ≈ 1.0，便于全局曝光计算
        raw.exposure = 0
        if raw.isLuminanceNoiseReductionSupported { raw.luminanceNoiseReductionAmount = settings.luminanceNR }
        if raw.isColorNoiseReductionSupported { raw.colorNoiseReductionAmount = settings.colorNR }
        if raw.isLensCorrectionSupported { raw.isLensCorrectionEnabled = true }   // 几何畸变校正（超广角需要）
        raw.isGamutMappingEnabled = true
        // 注意：boostShadowAmount 保持系统默认，不同系统版本对它的“中性值”定义不明确，贸然设为 0 可能压黑暗部。
    }

    /// 每次打开重新冲洗只保留当前 DNG 的一份小图。缓存只在 developQueue 访问，
    /// 关闭页面就随会话释放。导出始终从原始数据全尺寸冲洗。
    final class PreviewSource {
        let dng: Data
        fileprivate var cached: (settings: ProcessingSettings, contrast: Float, crop: CGFloat,
                                 bias: Float, extendedHighlights: Bool, scene: CIImage, frame: FrameParameters)?
        init(dng: Data) { self.dng = dng }
    }

    func preview(source: PreviewSource, look: LookParameters, biasEV: Float,
                 crop: CGFloat, settings: ProcessingSettings) throws -> CGImage {
        // 对比度影响自动曝光；柔光、光晕、颗粒和 LUT 只影响后面的渲染。
        if let c = source.cached, c.settings == settings, c.crop == crop,
           c.contrast == look.contrast, c.bias == biasEV,
           c.extendedHighlights == (look.filmProfile.x > 0) {
            return try render(c.scene, look: look, frame: c.frame, aspect: settings.aspect)
        }
        source.cached = nil
        let result = try develop(dng: source.dng, look: look, biasEV: biasEV, crop: crop,
                                 settings: settings, scale: 0.35, encode: false) { scene, frame in
            source.cached = (settings, look.contrast, crop, biasEV, look.filmProfile.x > 0, scene, frame)
        }
        return result.image
    }

    private func render(_ scene: CIImage, look: LookParameters, frame: FrameParameters,
                        aspect: FrameAspect) throws -> CGImage {
        let final = aspect.crop(pipeline.process(scene: scene, look: look, frame: frame).image)
        guard let cg = context.createCGImage(final, from: final.extent, format: .RGBA8,
                                              colorSpace: frame.outputGamut.colorSpace) else {
            throw DevelopError.renderFailed
        }
        return cg
    }

    /// - Parameters:
    ///   - scale: 1 = 全尺寸；小于 1 用于“重新冲洗”的快速预览
    ///   - encode: 是否编码 JPEG/HEIC
    func develop(dng: Data, look: LookParameters, biasEV: Float, crop: CGFloat,
                 settings: ProcessingSettings, scale: Float = 1, encode: Bool = true,
                 collectStats: Bool = true,
                 prepared: ((CIImage, FrameParameters) -> Void)? = nil) throws -> DevelopResult {
        guard let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else {
            throw DevelopError.cannotOpenRAW
        }
        let originalBaseline = raw.baselineExposure
        // 预览长边最多 1536，避免 48MP 的预览也走全尺寸光学渲染路径。
        let nativeLong = Float(max(raw.nativeSize.width, raw.nativeSize.height))
        let scale = prepared == nil ? scale : min(scale, 1536 * Float(max(crop, 1)) / max(nativeLong, 1))
        let needsStats = encode && collectStats
        let sourceProps = CGImageSourceCreateWithData(dng as CFData, nil).flatMap {
            CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [String: Any]
        }
        let exif = sourceProps?[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let iso = (exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue ?? 0
        let t = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue ?? 0
        let n = (exif?[kCGImagePropertyExifFNumber as String] as? NSNumber)?.floatValue ?? 0
        let shotEV100 = AutoExposure.ev100(iso: iso, exposureTime: t, fNumber: n)
        // 判断场景实际有多亮（中灰偏移、白墙门槛）用的 EV100 要加上 DNG 的 BaselineExposure：
        // 苹果每颗镜头的 RAW 数据刻度不同（同一面墙、同一时间：超广角 +1.0、主摄 +0.03、长焦 +1.4 档），
        // 不加时长焦把场景算暗约 1.5 档，被当成“更暗的房间”冲暗；加上后三颗镜头算出的墙亮度相差约 0.3 档。
        let sceneEV100 = shotEV100.map { $0 + originalBaseline }
        // 噪点上限（LowLight，等效 ISO ≤ 6400）里“正常曝光应有的提亮”也要加上它：长焦的数据本来就比主摄暗约 1.5 档，
        // 正常曝光也要多提亮这么多。不加时暗处长焦比主摄早 1.5 档被限住、冲得更暗。
        // 按苹果自己的标定（ISO 是按加了 BaselineExposure 的成片定的），同样的拍摄 ISO 允许同样的成片亮度。
        // 代价：长焦像素小，同样亮度下噪点比主摄多（这本来就是长焦的物理限制）。
        let shotISO: Float? = iso > 0 && iso.isFinite ? iso : nil
        let meterISO = shotISO.map { $0 / exp2f(originalBaseline) }
        var report = DevelopReport()
        report.iso = shotISO
        report.ev100 = shotEV100
        report.shutter = t > 0 && t.isFinite ? t : nil
        var tMark = CACurrentMediaTime()
        func lap() -> Int {
            let now = CACurrentMediaTime()
            defer { tMark = now }
            return Int(((now - tMark) * 1000).rounded())
        }
        Self.configure(raw, settings: settings)
        RAWDecoderInfo.record(raw)
        if scale < 0.999 {
            raw.scaleFactor = scale
        }

        // 自动亮度 + 自动白平衡：用缩小的草稿解码做统计
        var autoEV: Float = originalBaseline
        if !settings.hardwareExposure && settings.autoBrightness && settings.cameraMetered {
            // 草稿解码失败时仍保留设备测光，不能再叠加一次用户补偿。
            autoEV -= min(settings.captureOffset, 0) + biasEV + 1.0 / 3
        }
        var wbGains = settings.wbFixed ?? AutoWhiteBalance.identity
        var neutral = settings.wbNeutral
        let autoWB = settings.wbFixed == nil && settings.wbNeutral == nil && settings.wbStrength > 0.001
        // 草稿解码（小图）：自动亮度、自动白平衡、取景校准统计都用它，不再为统计额外渲染一遍全尺寸成片
        var statsSource: CIImage?
        var draftPeak: Float?        // 草稿小图里最亮的通道值（决定要不要多解码一份少曝的数据）
        if let small = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") {
            Self.configure(small, settings: settings)
            let native = small.nativeSize
            let longSide = Float(max(native.width, native.height))
            small.scaleFactor = min(1, 768 / max(longSide, 1))
            small.isDraftModeEnabled = true
            if let draft = draftSamples(small, crop: crop, aspect: settings.aspect) {
                let samples = draft.values
                var source = draft
                if (!settings.hardwareExposure && settings.autoBrightness) || autoWB {
                    if !settings.hardwareExposure, settings.autoBrightness,
                       let ev = AutoExposure.compute(rgba: samples, width: draft.width, height: draft.height, whiteLevel: 1.0,
                                                     contrast: ToneCurve.contrastExponent(look.contrast),
                                                     frameEV100: sceneEV100,
                                                     captureOffset: settings.captureOffset,
                                                     iso: meterISO, normalEV: LowLight.rawNormalEV,
                                                     protectBrightAreas: settings.protectBrightAreas) {
                        autoEV = settings.cameraMetered
                            ? LiveMetering.correction(candidate: ev, baseline: originalBaseline,
                                                      reserve: settings.captureOffset, userEV: biasEV,
                                                      frameEV100: shotEV100)
                            : ev
                    }
                    if autoWB {
                        // 拍摄时色温（系统自动白平衡测得的光源），决定允许往哪个方向校正多少
                        let asShot = small.neutralTemperature
                        let est = AutoWhiteBalance.estimate(rgba: samples, whiteLevel: 1.0, strength: settings.wbStrength,
                                                            sceneKelvin: asShot.isFinite ? asShot : nil)
                        if est.confidence > 0.001 {
                            // 首选：在 RAW 解码这一步改色温/色调（和 Lightroom / DNG 标准一样走相机色彩矩阵，颜色换算最准）
                            // 求不出来时退回：在线性数据上乘一组全局增益
                            if let solved = solveNeutral(small, crop: crop, aspect: settings.aspect, base: samples, estimate: est) {
                                neutral = solved.neutral
                                source = solved.draft
                            } else {
                                wbGains = est.gains
                            }
                        }
                    }
                }
                // 自动白平衡已复用验证图。重新冲洗沿用拍摄记录时不经过求解，
                // 保持原始测光不变，另按记录的色温检查高光和校准统计。
                if let saved = settings.wbNeutral {
                    small.neutralTemperature = saved.x
                    small.neutralTint = saved.y
                    if let corrected = draftSamples(small, crop: crop, aspect: settings.aspect) {
                        source = corrected
                    }
                }
                if needsStats { statsSource = Self.ciImage(source) }
                var peak: Float = 0
                for i in stride(from: 0, to: source.values.count, by: 4) {
                    peak = max(peak, source.values[i], source.values[i + 1], source.values[i + 2])
                }
                draftPeak = peak
                // 镜像的成片：统计小图也镜像，和取景帧逐格对得上（按颜色校准要逐格配对）
                if settings.mirror { statsSource = statsSource?.oriented(.upMirrored) }
            }
        }
        if let n = neutral {
            raw.neutralTemperature = n.x
            raw.neutralTint = n.y
        }
        report.statsMS = lap()
        report.autoEV = autoEV

        raw.exposure = 0
        guard var decoded = raw.outputImage else { throw DevelopError.cannotOpenRAW }
        // 快到解码器上限的地方换成少曝解码的数据（见 headroomEV）
        let headroom = max(Self.headroomEV, 0)
        // 着色器加载失败时（界面已有红色提示）处理链本身就是简化模式，这里也不合并
        // 整张都离解码器上限很远（草稿小图最亮处 < 0.6，留了余量：小图会把很小的亮点平均掉）就不用多解码，省一次全尺寸解码
        // 胶片质感开启时给小灯和细反光多留余量，避免缩图平均后误跳过少曝解码。
        let skipBelow: Float = look.filmProfile.x > 0 ? 0.42 : Self.headroomSkipBelow
        let needHeadroom = (draftPeak ?? 1) >= skipBelow
        if headroom > 0.001, needHeadroom, let k = KernelLibrary.kernels {
            guard let hr = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") else {
                throw DevelopError.cannotOpenRAW
            }
            Self.configure(hr, settings: settings)
            if scale < 0.999 { hr.scaleFactor = scale }
            hr.neutralTemperature = raw.neutralTemperature
            hr.neutralTint = raw.neutralTint
            hr.exposure = -headroom
            guard let hi = hr.outputImage,
                  let merged = k.headroomMerge.apply(extent: decoded.extent,
                                                     arguments: [decoded, hi, exp2f(headroom),
                                                                 Self.headroomBlend.x, Self.headroomBlend.y]) else {
                throw DevelopError.cannotOpenRAW
            }
            decoded = merged
            report.headroom = true
        }
        // RAW 解码只真正算一次：先把解码（和少曝合并）的结果算出来放进内存（半浮点，1200 万像素约 100 MB，冲完就释放）。
        // Core Image 是“用到时才算”，而且这里不缓存中间结果：胶片光学（柔光 / 光晕）要读原图三次，
        // 以前每读一次都重新解码 RAW（有少曝解码时每次解两份），一张最多解码 6 次，你实测“解码 + 处理”要 7 秒。
        // 数字变焦先裁再分配半浮点缓存，2x 时只需 1/4。画幅仍在光晕处理之后裁切。
        if settings.mirror { decoded = decoded.oriented(.upMirrored) }
        let scene = GPU.materialize(Self.centerCrop(decoded, factor: crop), context: context)
        report.decodeMS = lap()

        var frame = FrameParameters(autoEV: autoEV, biasEV: settings.hardwareExposure ? 0 : biasEV, whiteLevel: 1.0,
                                    outputGamut: settings.outputGamut, grainEnabled: true,
                                    seed: Float(Int.random(in: 0..<65_536)), dither: true, calibration: nil,
                                    wbGains: wbGains)
        frame.chromaNRSigma = LowLight.chromaSigma(iso: shotISO, longSide: max(scene.extent.width, scene.extent.height))
        frame.darkChromaFade = LowLight.fade(iso: shotISO)
        report.chromaSigma = frame.chromaNRSigma
        // 解码器最终用的色温 → 换算回传感器通道的矩阵（判断“真的快过曝”用，见 SensorHeadroom）
        frame.sensorMatrix = SensorHeadroom.matrix(dng: dng, temperature: raw.neutralTemperature)
        frame.sensorCap = true
        frame.liftMidtones = settings.hardwareExposure
        let cg = try render(scene, look: look, frame: frame, aspect: settings.aspect)
        prepared?(scene, frame)
        report.renderMS = lap()

        var stats: ImageStats?
        // 校准统计：和取景框完全相同的做法（缩小的场景数据 → 同一条处理链，不加颗粒、不抖动 → 240 像素）
        var statsFrame = frame
        statsFrame.grainEnabled = false
        statsFrame.dither = false
        statsFrame.chromaNRSigma = 0      // 240 像素的统计小图按格子平均，不需要（取景框也不做）
        if let src = statsSource,
           let px = Readback.rgba8(pipeline.process(scene: src, look: look, frame: statsFrame).statsImage,
                                   maxSide: PreviewProcessor.analysisSize, context: context,
                                   colorSpace: ColorSpaces.sRGB) {
            stats = ImageStats.compute(rgba8: px.bytes, width: px.width, height: px.height)
        }

        // 缩略图从已经渲染好的成片缩小（以前从处理链重新算一遍全尺寸成片再缩小，你实测“统计 + 缩略图”2.7 秒）
        var thumb: CGImage?
        if encode {
            let small = Readback.downscaled(CIImage(cgImage: cg), maxSide: 360)
            thumb = context.createCGImage(small.image,
                from: CGRect(x: 0, y: 0, width: small.width, height: small.height),
                format: .RGBA8, colorSpace: ColorSpaces.sRGB)
        }

        report.extraMS = lap()
        var encoded: Data?
        if encode {
            guard let data = PhotoEncoder.encode(cg, format: settings.fileFormat, quality: settings.quality,
                                                 gamut: settings.outputGamut, sourceProperties: sourceProps) else {
                throw DevelopError.encodeFailed
            }
            encoded = data
        }

        report.encodeMS = lap()
        return DevelopResult(encoded: encoded, uti: settings.fileFormat.uti, image: cg, thumbnail: thumb, stats: stats,
                             wbGains: wbGains, wbNeutral: neutral, report: report)
    }

    // MARK: - RAW 白平衡求解

    private typealias Draft = (values: [Float], width: Int, height: Int)

    private func draftSamples(_ filter: CIRAWFilter, crop: CGFloat, aspect: FrameAspect) -> (values: [Float], width: Int, height: Int)? {
        guard let img = filter.outputImage else { return nil }
        return Readback.rgbaFloat(aspect.crop(Self.centerCrop(img, factor: crop)), maxSide: 512, context: context)
    }

    static func ciImage(_ s: (values: [Float], width: Int, height: Int)) -> CIImage {
        let data = s.values.withUnsafeBufferPointer { Data(buffer: $0) }
        return CIImage(bitmapData: data, bytesPerRow: s.width * 16,
                       size: CGSize(width: s.width, height: s.height),
                       format: .RGBAf, colorSpace: ColorSpaces.linearP3)
    }

    /// 求 RAW 白平衡（色温 K, 色调），让“灰色像素”的颜色按 AutoWhiteBalance 估计的量移动。
    ///
    /// 做法（和 RAW 软件调白平衡一样，只是自动求值）：
    ///  1. 记下 DNG 的拍摄时色温 T0 / 色调 t0，以及这批灰色像素现在的颜色坐标；
    ///  2. 分别把色温挪一点（12 mired）、色调挪一点（6），各解码一次草稿，量出灰色像素颜色怎么变（2×2 雅可比矩阵）；
    ///  3. 解出需要的色温/色调变化，限幅（±150 mired、±40 色调）；
    ///  4. 再解码一次验证：结果没有按预期移动就放弃，退回增益方式。
    /// 色温在 mired（1e6/K）里线性插值，这是色温的感知均匀刻度。
    private func solveNeutral(_ f: CIRAWFilter, crop: CGFloat, aspect: FrameAspect, base: [Float],
                              estimate est: AutoWhiteBalance.Estimate) -> (neutral: SIMD2<Float>, draft: Draft)? {
        let t0 = f.neutralTemperature
        let tint0 = f.neutralTint
        guard t0.isFinite, t0 > 1000, t0 < 100_000, tint0.isFinite else { return nil }
        guard let c0 = AutoWhiteBalance.neutralCoordinates(rgba: base, weights: est.weights) else { return nil }
        defer {
            f.neutralTemperature = t0
            f.neutralTint = tint0
        }
        func measure(_ t: Float, _ tint: Float) -> SIMD2<Float>? {
            f.neutralTemperature = t
            f.neutralTint = tint
            guard let s = draftSamples(f, crop: crop, aspect: aspect)?.values, s.count == base.count else { return nil }
            return AutoWhiteBalance.neutralCoordinates(rgba: s, weights: est.weights)
        }
        let mired0 = 1_000_000 / t0
        let dM: Float = 12
        let dT: Float = 6
        guard mired0 - dM > 10,
              let c1 = measure(1_000_000 / (mired0 - dM), tint0),
              let c2 = measure(t0, tint0 + dT) else { return nil }

        // 雅可比矩阵：列 1 = 每降低 1 mired（变暖），列 2 = 每增加 1 色调（偏品红）
        let j11 = (c1.x - c0.x) / dM, j21 = (c1.y - c0.y) / dM
        let j12 = (c2.x - c0.x) / dT, j22 = (c2.y - c0.y) / dT
        let det = j11 * j22 - j12 * j21
        guard abs(det) > 1e-8, abs(j11) > 1e-5 else { return nil }
        let ra = est.deltaTemperature
        let rb = est.deltaTint
        let dMired = min(max((j22 * ra - j12 * rb) / det, -150), 150)
        let dTint = min(max((-j21 * ra + j11 * rb) / det, -40), 40)
        let mired = mired0 - dMired
        guard mired > 20 else { return nil }
        let t = min(max(1_000_000 / mired, 1800), 50_000)
        let tint = tint0 + dTint

        // 验证：色温方向至少达到预期的一半、并且没有反向
        f.neutralTemperature = t
        f.neutralTint = tint
        guard let verified = draftSamples(f, crop: crop, aspect: aspect),
              verified.values.count == base.count,
              let c3 = AutoWhiteBalance.neutralCoordinates(rgba: verified.values, weights: est.weights) else { return nil }
        let achieved = c3.x - c0.x
        if abs(ra) > 0.02 {
            guard achieved * ra > 0, abs(achieved) > 0.5 * abs(ra), abs(achieved) < 1.6 * abs(ra) else { return nil }
        }
        return (SIMD2<Float>(t, tint), verified)
    }

    /// 2x 镜头 = 主摄中心裁切。Bayer RAW 不包含数码变焦，所以在这里裁（成片约 300 万像素，不做插值放大）。
    static func centerCrop(_ image: CIImage, factor: CGFloat) -> CIImage {
        let e = image.extent
        var img = image
        if factor > 1.01 {
            let w = (e.width / factor).rounded()
            let h = (e.height / factor).rounded()
            let r = CGRect(x: (e.minX + (e.width - w) / 2).rounded(), y: (e.minY + (e.height - h) / 2).rounded(),
                           width: w, height: h)
            img = img.cropped(to: r)
        }
        let x = img.extent
        return img.transformed(by: CGAffineTransform(translationX: -x.minX, y: -x.minY))
    }
}
