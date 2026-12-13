import CoreImage
import simd
import CoreImage.CIFilterBuiltins
import Foundation

enum OutputGamut: String, CaseIterable, Identifiable, Codable {
    case sRGB
    case displayP3

    var id: String { rawValue }
    var title: String { self == .sRGB ? "sRGB（兼容性最好，推荐）" : "Display P3（广色域）" }
    var colorSpace: CGColorSpace { self == .sRGB ? ColorSpaces.sRGB : ColorSpaces.displayP3 }
}

/// 风格层参数（来自当前风格 + 用户调节）
struct LookParameters {
    var lut: BakedLUT? = nil
    // x 是光学和乳剂强度，y 是染料层响应。负片为正，反转片为负，黑白片为零。
    var filmProfile = SIMD2<Float>(repeating: 0)

    static func profile(_ style: FilmStyle, _ a: StyleAdjustments, native: Bool) -> SIMD2<Float> {
        guard native, style.native != nil else { return .zero }
        let amount = min(max(a.filmTexture, 0), 1) * min(max(a.strength, 0), 1)
        let dye: Float = style.isMonochrome || style.category == .blackWhite ? 0 :
            (style.category == .slide ? -amount : amount)
        return SIMD2(amount, dye)
    }
    var grain: Float = 0          // 0…1
    var grainSize: Float = 1      // 0.5…2
    var halation: Float = 0       // 0…1
    var bloom: Float = 0          // 柔光 0…1
    var vignette: Float = 0       // 0…1
    var exposureEV: Float = 0     // -2…2
    var contrast: Float = 0       // -1…1
    var saturation: Float = 0     // -1…1
    var temperature: Float = 0    // -1（冷）…1（暖）
    var skinDeYellow: Float = 0   // 原片肤色去黄强度（0 = 关，1 = 默认；套 LUT 的风格不用）
}

/// 每一帧 / 每一张照片的参数
struct FrameParameters {
    var autoEV: Float = 0             // 自动亮度算出的全局曝光（EV）
    var biasEV: Float = 0             // 拍摄时的曝光补偿
    var whiteLevel: Float = 1         // 增益前的“传感器白点”（RAW = 1.0；取景框 = 视频白反推值）
    var outputGamut: OutputGamut = .sRGB
    var grainEnabled = true
    var seed: Float = 0
    var dither = true
    var calibration: CalibrationCurve? = nil   // 仅取景框使用
    var wbGains = SIMD3<Float>(1, 1, 1)        // 自动白平衡校正增益（AutoWhiteBalance）
    /// 暗光去彩色噪点：颜色模糊半径（这张图的像素；0 = 不做）。只给 RAW 成片用（取景视频系统已经降过噪）
    var chromaNRSigma: Float = 0
    /// 暗光颜色淡出强度（0…1，按 ISO 定，取景框和成片一样，见 LowLight）
    var darkChromaFade: Float = 0
    /// 场景线性 P3 → 传感器通道（到顶 = 1）的矩阵；只有 RAW 成片有（见 SensorHeadroom）。nil = 按白平衡后的最大通道判断
    var sensorMatrix: simd_float3x3? = nil
    /// 成片：传感器真的满了的地方在第 1 步封顶（见 zsSceneGrade）。取景框的视频已经被系统渲染、截断过，不用
    var sensorCap = false
}

/// 高 ISO 的暗光处理（“暗处保持暗、没有彩色斑点”，像老 iPhone 那样）。
///
/// 原理：光越暗，每个像素收到的光子越少，随机起伏（噪声）占比越大；颜色是红绿蓝三种像素对比算出来的，
/// 三者各自乱跳，算出的颜色就成了红绿紫的彩色斑点。人眼对颜色细节远不如对明暗细节敏感（JPEG 本来就把颜色存成一半分辨率），
/// 所以只把颜色在小范围里平均（在线性光里算；亮度一点不动，不涂抹细节、不锐化），并在很暗、颜色几乎全是噪声的地方把颜色淡掉。
/// 取景视频系统已经叠帧降过噪、很暗处本来就不显示颜色，所以颜色淡出两边都做（保持一致），颜色模糊只给 RAW 成片。
enum LowLight {
    /// 感光度上限（“等效 ISO”）：超过的部分不再提亮——暗场景拍出来就是暗的，噪点不被放大。
    /// 老 iPhone 的上限约 ISO 2000；iPhone 15 Pro 主摄传感器面积约大 4 倍（约 2 档），同样的噪声水平约在 ISO 6400–8000
    static let isoCeiling: Float = 6400

    /// 噪点由“最后显示成中灰的那块地方收到了多少光”决定，不只看拍摄 ISO：
    /// 相机曝光不够（ISO 到顶、快门到顶）时，冲洗再提亮 N 档，噪点也同样放大 N 档。
    /// 所以等效 ISO = 拍摄 ISO × 2^(冲洗提亮 − 正常曝光应有的提亮)，限制在 isoCeiling 以内：
    ///   提亮 ≤ normalEV + log2(上限 / 拍摄 ISO)
    /// normalEV：曝光正常时这条处理链的提亮量。RAW（传感器白 = 1）按 ISO 12232 饱和法，
    /// 正常曝光的 18% 灰落在白点的 12.8%（10/78），提亮 log2(0.18/0.128) ≈ 0.5 档；
    /// 取景视频是相机按正常曝光渲染好的，反推回去提亮约 0 档。
    static let rawNormalEV: Float = 0.5

    /// 限制后的提亮量（EV）。只往暗的方向改
    static func limited(ev: Float, iso: Float?, normalEV: Float) -> Float {
        guard let iso, iso > 0 else { return ev }
        return min(ev, normalEV + log2f(isoCeiling / iso))
    }

    /// ISO 在 lo…hi（按档）之间平滑从 0 过渡到 1
    private static func ramp(_ iso: Float?, _ lo: Float, _ hi: Float) -> Float {
        guard let iso, iso > 0 else { return 0 }
        return ColorMath.smoothstep(log2f(lo), log2f(hi), log2f(iso))
    }

    /// 颜色淡出强度：ISO 1600 以下不做，6400 起全开
    static func fade(iso: Float?) -> Float { ramp(iso, 1600, 6400) }

    /// 颜色模糊半径（4032 像素长边时，最多 8 像素；ISO 800 以下不做）。
    /// 8 像素是长边的 0.2%，正常看照片看不出颜色变“软”；对 ISO 12500 这种约 5–10 像素大小的彩色斑块才压得住
    static func chromaSigma(iso: Float?, longSide: CGFloat) -> Float {
        let s = ramp(iso, 800, 6400)
        return s < 0.001 ? 0 : 8 * s * Float(longSide) / 4032
    }

    /// 颜色淡出的亮度范围（曝光增益之后场景线性的亮度 Y；中灰 = 0.18）：
    /// 0.001（中灰下约 7.5 档）以下完全无色，0.0156（中灰下约 3.5 档）以上不动
    static let fadeLo: Float = 0.001
    static let fadeHi: Float = 0.0156
}

struct PipelineOutput {
    /// 最终图像（已做输出色域映射、抖动；取景框还套了校准曲线）
    let image: CIImage
    /// 统计用图像：套完 LUT、加颗粒之前（取景框和成片在同一位置取样，用于自动校准）
    let statsImage: CIImage
}

/// 成片与取景框共用的唯一处理链。
///
/// 顺序（全部在 RGBAh 半浮点、线性 Display P3 工作空间中进行）：
///  1. 场景线性：传感器到顶封顶（仅成片）→ 色温增益 × 全局曝光 × 光学暗角（zsSceneGrade）
///  1.5 高 ISO 暗光：去彩色噪点 + 很暗处颜色淡出，亮度不动     （zsChromaMerge，见 LowLight）
///  4.5 高 ISO：套完风格后再去一次彩色噪点（LUT 会把暗处的明暗噪点变成颜色），只给 RAW 成片
///  2. 胶片光学：柔光（全部光按比例散射，能量守恒）+ 光晕（感红层被片基反射光再曝光）
///     过曝像素按估计补回能量再散射；没有亮度门槛                 （zsClipMask / zsScatterSource / zsFilmScatter）
///  3. 全局色调：log 空间 S 曲线 + 柔和高光滚降 + 饱和度 + 色域映射（zsTone）
///  4. 胶片 LUT：先平滑映射进 sRGB 色域 → 转 sRGB 编码 → CIColorCube（浮点数据）→ 转回线性
///  5. 颗粒（zsGrain）
///  6. 输出色域平滑映射（zsGamutCompress）
///  7. （仅取景框）自动校准曲线
///  8. 在输出编码空间加 ±1 LSB 三角抖动（zsDither），之后才由 CIContext 量化为 8 位
///
/// 原生版胶片风格（BakedLUT.logDomain 非空）把 3、4 两步换成：zsLogEncode（场景线性 → 档数对数编码）
/// → 原生版 LUT（胶片影调 + 胶片颜色，输出 sRGB 编码）→ 转回线性。见 NativeFilm。
///
/// 每个实例内部的 CIFilter 都被复用，不会每帧重新创建；每个线程/队列各用一个实例。
final class ImagePipeline {
    private let blurMask = CIFilter.gaussianBlur()
    private let preBlur = CIFilter.gaussianBlur()
    private let blur1 = CIFilter.gaussianBlur()
    private let blur2 = CIFilter.gaussianBlur()
    private let blur3 = CIFilter.gaussianBlur()
    private let blur4 = CIFilter.gaussianBlur()
    private let cube = CIFilter.colorCube()
    private var cubeKey: String?
    private let domainFilter = CIFilter.colorMatrix()
    private let curves: CIFilter? = CIFilter(name: "CIColorCurves")
    private var curvesValue: CalibrationCurve?
    /// 按颜色校准（3D LUT），有按颜色校准数据的镜头用它代替上面的 CIColorCurves
    private let calibrationCube: CIFilter? = CIFilter(name: "CIColorCubeWithColorSpace")
    private var cubeValue: CalibrationCurve?

    func process(scene: CIImage, look: LookParameters, frame: FrameParameters) -> PipelineOutput {
        let extent = scene.extent
        guard let k = KernelLibrary.kernels else {
            return fallback(scene: scene, look: look, frame: frame)
        }

        // 原生版胶片 LUT 带曝光校准（见 BakedLUT.exposureTrim）
        let trim: Float = look.lut.flatMap { $0.logDomain != nil ? $0.exposureTrim : nil } ?? 0
        let totalEV = frame.autoEV + frame.biasEV + look.exposureEV + trim
        let gain = exp2f(totalEV)
        let curve = ToneCurve(contrast: ToneCurve.contrastExponent(look.contrast),
                              white: frame.whiteLevel * gain)
        let halfDiag = 0.5 * hypot(extent.width, extent.height)
        let roi: CIKernelROICallback = { _, rect in rect }

        // 1. 场景线性
        let texture = look.filmProfile.x
        let profile = CIVector(x: CGFloat(texture), y: CGFloat(look.filmProfile.y))
        let lensRadius = min(2.4, max(extent.width, extent.height) / 3200)
        let margin = texture > 0 ? ceil(lensRadius) + 1 : 0
        var gradeArgs: [Any] = [texture > 0 ? scene.clampedToExtent() : scene,
                                Self.whiteBalanceGains(look.temperature, auto: frame.wbGains),
                                gain,
                                CIVector(x: extent.midX, y: extent.midY),
                                Float(1 / max(halfDiag, 1)),
                                look.vignette,
                                frame.sensorCap ? frame.whiteLevel : Float.greatestFiniteMagnitude]
        gradeArgs += Self.sensorRows(Self.useSensorHeadroom ? frame.sensorMatrix : nil) as [Any]
        gradeArgs.append(CIVector(x: CGFloat(texture), y: lensRadius))
        var img = k.grade.apply(extent: extent, roiCallback: { _, rect in
            rect.insetBy(dx: -margin, dy: -margin)
        }, arguments: gradeArgs) ?? scene

        // 1.5 暗光：去彩色噪点、很暗处颜色淡出（只换颜色，亮度不动；见 LowLight）
        if frame.chromaNRSigma > 0.01 || frame.darkChromaFade > 0.001 {
            img = cleanChroma(img, sigma: frame.chromaNRSigma, fade: frame.darkChromaFade, kernels: k, extent: extent)
        }

        // 2. 胶片光学：柔光 + 光晕
        if look.halation > 0.001 || look.bloom > 0.001 {
            img = applyFilmOptics(img, kernels: k, clipLevel: frame.whiteLevel * gain,
                                  bloom: look.bloom, halation: look.halation, extent: extent)
        }

        let sat: Float = look.saturation >= 0 ? 1 + 0.6 * look.saturation : 1 + look.saturation
        if let lut = look.lut, let logDomain = lut.logDomain {
            // 3+4. 原生版：影调曲线和胶片颜色都在 LUT 里，直接吃场景线性数据（不经过 zsTone）
            img = applyNativeLUT(img, source: scene, white: frame.whiteLevel, lut: lut, logDomain: logDomain, kernels: k, extent: extent,
                                 contrastK: 1 + 0.35 * look.contrast, saturation: sat,
                                 clipLevel: frame.whiteLevel * gain,
                                 sensor: Self.useSensorHeadroom ? frame.sensorMatrix : nil, profile: profile)
        } else {
            // 3. 全局色调
            var toneArgs: [Any] = [img, curve.c, curve.S, curve.G, ToneCurve.capKnee, sat, Float(0.80), Float(0.35),
                                   // 只给原片：套 LUT 的风格保持原来的输入，观感不变
                                   (Self.keepPerceptualHue && look.lut == nil) ? Float(1) : Float(0),
                                   max(frame.whiteLevel * gain, 1e-4), Self.clipFadeStart]
            toneArgs += Self.sensorRows(Self.useSensorHeadroom ? frame.sensorMatrix : nil) as [Any]
            toneArgs.append(look.lut == nil ? look.skinDeYellow : Float(0))
            img = k.tone.apply(extent: extent, arguments: toneArgs) ?? img

            // 4. LUT
            if let lut = look.lut {
                img = applyLUT(img, lut: lut, kernels: k, extent: extent)
            }
        }
        // 4.5 高 ISO：套完风格后再去一次彩色噪点（只给 RAW 成片）。
        // 胶片 LUT 的颜色随明暗变（暗部偏某种色调），暗处的明暗噪点经过 LUT 就变成了彩色噪点
        // （实测 17 个 LUT：纯灰只带明暗噪点，过 Velvia / Kodachrome / Superia 后彩点 0.03–0.04，黑白 LUT 为 0）。
        // 只把颜色在小范围平均：风格本身的色调（平均颜色）保留，乱跳的颜色去掉；不淡出（不动风格的暗部色调）
        if frame.chromaNRSigma > 0.01 && (look.lut != nil) {
            img = cleanChroma(img, sigma: frame.chromaNRSigma, fade: 0, kernels: k, extent: extent)
        }
        let statsImage = img

        // 5. 颗粒
        if frame.grainEnabled && look.grain > 0.001 {
            let longSide = Float(max(extent.width, extent.height))
            // 颗粒尺寸与输出分辨率挂钩：以 4032 像素长边为基准
            let cell = 1.4 * look.grainSize * longSide / 4032
            img = k.grain.apply(
                extent: extent,
                roiCallback: roi,
                arguments: [img, look.grain, cell, frame.seed, CIVector(x: extent.minX, y: extent.minY), profile]
            ) ?? img
        }

        // 6. 输出色域
        img = k.gamut.apply(
            extent: extent,
            arguments: [img, frame.outputGamut == .sRGB ? Float(1) : Float(0), Float(0.90),
                        // 胶片风格的颜色由 LUT 决定，这一步只给原片保持色相（不动风格的观感）
                        (Self.keepPerceptualHue && look.lut == nil) ? Float(1) : Float(0)]
        ) ?? img

        // 7. 取景框校准
        if let cal = frame.calibration, !cal.isIdentity, cal.hasColorModel, let cube = calibrationCube {
            // 只在校准数据变化时（拍完一张）重建 LUT
            if cubeValue != cal {
                cube.setValue(25, forKey: "inputCubeDimension")
                cube.setValue(cal.cubeData(size: 25), forKey: "inputCubeData")
                cube.setValue(ColorSpaces.sRGB, forKey: "inputColorSpace")
                cubeValue = cal
            }
            defer { cube.setValue(nil, forKey: kCIInputImageKey) }
            cube.setValue(img, forKey: kCIInputImageKey)
            if let o = cube.outputImage { img = o.cropped(to: extent) }
        } else if let cal = frame.calibration, !cal.isIdentity, let curves {
            if curvesValue != cal {
                curves.setValue(cal.curvesData(), forKey: "inputCurvesData")
                curves.setValue(CIVector(x: 0, y: 1), forKey: "inputCurvesDomain")
                curves.setValue(ColorSpaces.sRGB, forKey: "inputColorSpace")
                curvesValue = cal
            }
            defer { curves.setValue(nil, forKey: kCIInputImageKey) }
            curves.setValue(img, forKey: kCIInputImageKey)
            if let o = curves.outputImage { img = o.cropped(to: extent) }
        }

        // 8. 抖动（在输出编码空间中）
        if frame.dither {
            let cs = frame.outputGamut.colorSpace
            if let enc = img.matchedFromWorkingSpace(to: cs),
               let d = k.dither.apply(extent: extent, roiCallback: roi,
                                      arguments: [enc, Float(1.0 / 255.0), frame.seed]),
               let back = d.matchedToWorkingSpace(from: cs) {
                img = back
            }
        }

        return PipelineOutput(image: img.cropped(to: extent), statsImage: statsImage.cropped(to: extent))
    }

    /// 只换颜色、亮度不动：在线性光里用附近的平均颜色、自己的亮度（sigma > 0 时），很暗处颜色按 fade 淡出。见 LowLight
    private func cleanChroma(_ img: CIImage, sigma: Float, fade: Float, kernels k: ZSKernels, extent: CGRect) -> CIImage {
        let useBlur = sigma > 0.01
        let blurred = useBlur
            ? img.clampedToExtent().applyingGaussianBlur(sigma: Double(sigma)).cropped(to: extent)
            : img
        return k.chromaMerge.apply(extent: extent,
                                   arguments: [img, blurred, Float(useBlur ? 1 : 0), fade,
                                               LowLight.fadeLo, LowLight.fadeHi]) ?? img
    }

    // MARK: - 胶片光学（柔光 + 光晕）

    /// 柔光最大散射比例（滑块 100% 时）：8% 的光被散射到大范围（约相当于 1/8 黑柔焦镜加上乳剂本身的漫射）
    static let bloomMax: Float = 0.08
    /// 光晕最大反射比例（滑块 100% 时），分通道：感红层最多、感绿层少、感蓝层在最上面没有
    static let halationMax = SIMD3<Float>(0.14, 0.035, 0)

    /// 原理见 zsFilmScatter。所有半径按画面长边的比例，所以取景框和成片（分辨率不同）效果一致
    /// 散射计算用的缩小图长边（像素）。柔光、光晕都是很柔的大范围光（最小一级也有长边 0.3%），
    /// 在约 1024 像素的小图上算和在原图上算看不出区别；1200 万像素原图上直接做 8% 的大模糊，
    /// Core Image 会把几级模糊和合成拼成一个很大的 GPU 程序，实测在模拟器里编译失败（出图大块变黑），也慢得多。
    static let opticsWorkLong: CGFloat = 1024

    func applyFilmOptics(_ img: CIImage, kernels k: ZSKernels, clipLevel: Float,
                                 bloom: Float, halation: Float, extent: CGRect) -> CIImage {
        let clip = max(clipLevel, 1e-4)
        let longSide = max(extent.width, extent.height)
        guard longSide >= 2 else { return img }
        let useBloom = bloom > 0.001
        let useHalo = halation > 0.001
        guard useBloom || useHalo else { return img }
        // CIImage 已包含渲染所需的输入。复用滤镜时不让它持有上一帧的 RAW 数据。
        defer {
            preBlur.inputImage = nil
            blurMask.inputImage = nil
            blur1.inputImage = nil
            blur2.inputImage = nil
            blur3.inputImage = nil
            blur4.inputImage = nil
        }
        // 缩小：先按缩小倍数做一点模糊（防止细小的亮点在缩小时漏掉或闪烁，能量守恒），再线性采样。
        let s = min(1, Self.opticsWorkLong / longSide)
        let toSmall = CGAffineTransform(translationX: -extent.minX, y: -extent.minY).concatenating(CGAffineTransform(scaleX: s, y: s))
        let toFull = toSmall.inverted()
        let smallExtent = CGRect(x: 0, y: 0, width: (extent.width * s).rounded(.up), height: (extent.height * s).rounded(.up))
        let L = Float(max(smallExtent.width, smallExtent.height))
        // 大图（成片）：缩小图的每一步都先实际算出来放进内存，后面只读这块内存。
        // 1200 万像素的成片 Core Image 会分块渲染，只靠懒计算 + insertingIntermediate 时，
        // CI 测试里真实照片的后一半渲染成了纯黑（9f9deb9 之后仍然 50% 黑）。取景框是小图，保持原来的做法。
        let explicit = longSide > Self.opticsExplicitAbove
        func fix(_ im: CIImage) -> CIImage {
            explicit ? materialize(im.cropped(to: smallExtent)) : im.cropped(to: smallExtent)
        }
        func shrink(_ im: CIImage) -> CIImage {
            guard s < 1 else { return im.transformed(by: toSmall) }
            preBlur.inputImage = im.clampedToExtent()
            preBlur.radius = Float(0.5 / s)
            let blurred = preBlur.outputImage ?? im.clampedToExtent()
            return blurred.transformed(by: toSmall).cropped(to: smallExtent)
        }
        func grow(_ im: CIImage) -> CIImage {
            // 小图算完先落成中间结果，原图的合成只读它（GPU 程序不会拼得过大）；放大用线性插值
            let small = explicit ? im : im.cropped(to: smallExtent).insertingIntermediate()
            return small.clampedToExtent().transformed(by: toFull).cropped(to: extent)
        }

        // 1. 过曝程度（原图上判断，小灯泡也算得到）→ 缩小 → 模糊成“周围过曝面积比例”
        guard let mask = k.clipMask.apply(extent: extent, arguments: [img, clip]) else { return img }
        blurMask.inputImage = fix(shrink(mask)).clampedToExtent()
        blurMask.radius = 0.012 * L
        guard let fracSmall = blurMask.outputImage.map(fix) else { return img }
        let frac = grow(fracSmall)
        // 2. 散射源（原图上按过曝程度补回能量）→ 缩小 → 四级模糊
        guard let source = k.scatterSource.apply(extent: extent, arguments: [img, frac, clip]) else { return img }
        let clamped = fix(shrink(source)).clampedToExtent()
        // 只有同时启用时才需要四个半径。两层共用的模糊图在同一次渲染中复用。
        func blur(_ filter: CIFilter & CIGaussianBlur, _ radius: Float) -> CIImage? {
            filter.inputImage = clamped
            filter.radius = radius * L
            return filter.outputImage?.cropped(to: smallExtent)
        }
        guard let near = blur(blur2, 0.010), let mid = blur(blur3, 0.030) else { return img }
        var diffuse: CIImage?
        var reflected: CIImage?
        if useBloom {
            guard let far = blur(blur4, 0.080),
                  let mix = k.mix3.apply(extent: smallExtent, arguments: [
                    near, mid, far, CIVector(x: 0.50, y: 0.34, z: 0.16)
                  ]) else { return img }
            diffuse = grow(fix(mix))
        }
        if useHalo {
            guard let tight = blur(blur1, 0.003),
                  let mix = k.mix3.apply(extent: smallExtent, arguments: [
                    tight, near, mid, CIVector(x: 0.48, y: 0.38, z: 0.14)
                  ]) else { return img }
            reflected = grow(fix(mix))
        }
        // 关闭的输入系数为零，直接复用另一张图，不额外渲染或分配一层。
        guard let active = diffuse ?? reflected else { return img }
        let h = Self.halationMax * (useHalo ? min(halation, 1) : 0)
        return k.filmScatter.apply(
            extent: extent,
            arguments: [img, frac, diffuse ?? active, reflected ?? active, clip,
                        useBloom ? Self.bloomMax * min(bloom, 1) : Float(0),
                        CIVector(x: CGFloat(h.x), y: CGFloat(h.y), z: CGFloat(h.z))]
        ) ?? img
    }

    /// 原生胶片算法里“快到顶时往白色走”从哪里开始（占传感器到顶值的比例；0.5 = 离到顶 1 档）。
    /// 试过 0.8（约 1/3 档）：真实样片天空保留更多颜色，但合成测试里亮肤色、橙、青在快到顶时偏黄 / 偏紫 25–48°
    /// （苹果解码器在快到顶时颜色就开始偏，以前 1 档的过渡把它遮住了），黑白灰阶亮度回落也变大，CI 判退步，所以退回 0.5。
    /// 要改得先查清解码器从多少开始偏（测试已记录解码器原始输出 decoded_hue_ramps）。
    static var clipFadeStart: Float = 0.5
    /// “快到顶”按传感器通道判断（SensorHeadroom）：把颜色换算回传感器的三个通道，看离传感器到顶还有多远。
    /// 以前（关着时）看的是解码后 P3 的最大通道，但苹果解码器在 exposure = 0 时把每个通道截在 1.0，
    /// 红、橙、亮肤色在传感器远没到顶时就被截住，被当成“快过曝”往白拉（红车变粉、天空大片发白）。
    /// 现在成片少曝解码（RAWDeveloper.headroomEV），解码器不再截断，可以按传感器判断了。
    static var useSensorHeadroom = true

    /// 高光走向白、色域收缩、饱和度调整时保持 Oklab 色相（Abney 效应校正，见 zs::keepOklabHue）。
    /// 测试里关掉它出“改之前（对照）”。
    static var keepPerceptualHue = true

    /// 长边超过这个像素数的图，光学效果的缩小图逐步实际渲染（见 applyFilmOptics）
    static let opticsExplicitAbove: CGFloat = 2048
    private lazy var opticsContext: CIContext = GPU.makeContext(cacheIntermediates: false)

    /// 把一张小图实际渲染进内存（RGBA 半浮点，线性 Display P3 = 工作空间，数值原样保留），返回只读这块内存的 CIImage
    private func materialize(_ im: CIImage) -> CIImage {
        let r = im.extent
        let w = max(1, Int(r.width.rounded(.up))), h = max(1, Int(r.height.rounded(.up)))
        let rowBytes = w * 8
        var data = Data(count: rowBytes * h)
        data.withUnsafeMutableBytes { p in
            guard let base = p.baseAddress else { return }
            opticsContext.render(im, toBitmap: base, rowBytes: rowBytes,
                                 bounds: CGRect(x: r.minX, y: r.minY, width: CGFloat(w), height: CGFloat(h)),
                                 format: .RGBAh, colorSpace: ColorSpaces.linearP3)
        }
        return CIImage(bitmapData: data, bytesPerRow: rowBytes, size: CGSize(width: w, height: h),
                       format: .RGBAh, colorSpace: ColorSpaces.linearP3)
            .transformed(by: CGAffineTransform(translationX: r.minX, y: r.minY))
    }

    // MARK: - LUT

    private func applyLUT(_ img: CIImage, lut: BakedLUT, kernels k: ZSKernels, extent: CGRect) -> CIImage {
        // 先在线性空间把颜色平滑映射进 sRGB 色域，避免 LUT 输入端被硬裁切造成色相偏移
        guard let safe = k.gamut.apply(extent: extent, arguments: [img, Float(1), Float(0.85), Float(0)]),
              var encoded = safe.matchedFromWorkingSpace(to: ColorSpaces.sRGB) else { return img }

        if lut.hasCustomDomain {
            let span = lut.domainMax - lut.domainMin
            defer { domainFilter.inputImage = nil }
            domainFilter.inputImage = encoded
            domainFilter.rVector = CIVector(x: CGFloat(1 / span.x), y: 0, z: 0, w: 0)
            domainFilter.gVector = CIVector(x: 0, y: CGFloat(1 / span.y), z: 0, w: 0)
            domainFilter.bVector = CIVector(x: 0, y: 0, z: CGFloat(1 / span.z), w: 0)
            domainFilter.aVector = CIVector(x: 0, y: 0, z: 0, w: 1)
            domainFilter.biasVector = CIVector(x: CGFloat(-lut.domainMin.x / span.x),
                                               y: CGFloat(-lut.domainMin.y / span.y),
                                               z: CGFloat(-lut.domainMin.z / span.z),
                                               w: 0)
            encoded = domainFilter.outputImage ?? encoded
        }

        if cubeKey != lut.key {
            cube.cubeDimension = Float(lut.dimension)
            cube.cubeData = lut.data      // 32 位浮点数据，原文件精度
            cubeKey = lut.key
        }
        defer { cube.inputImage = nil }
        cube.inputImage = encoded
        guard let out = cube.outputImage,
              let linear = out.matchedToWorkingSpace(from: ColorSpaces.sRGB) else { return img }
        return linear.cropped(to: extent)
    }

    private func applyNativeLUT(_ img: CIImage, source: CIImage, white: Float, lut: BakedLUT, logDomain: SIMD2<Float>, kernels k: ZSKernels,
                                extent: CGRect, contrastK: Float, saturation: Float, clipLevel: Float,
                                sensor: simd_float3x3?, profile: CIVector) -> CIImage {
        let clip = max(clipLevel, 1e-4)
        let rows = Self.sensorRows(sensor)
        guard let encoded = k.logEncode.apply(
            extent: extent,
            arguments: [img, logDomain.x, logDomain.y - logDomain.x, contrastK, saturation, clip, Self.clipFadeStart,
                        rows[0], rows[1], rows[2], profile]
        ) else { return img }
        if cubeKey != lut.key {
            cube.cubeDimension = Float(lut.dimension)
            cube.cubeData = lut.data
            cubeKey = lut.key
        }
        defer { cube.inputImage = nil }
        cube.inputImage = encoded
        guard let out = cube.outputImage,
              let linear = out.matchedToWorkingSpace(from: ColorSpaces.sRGB) else { return img }
        let faded = k.clipFade.apply(extent: extent, arguments: [linear.cropped(to: extent), img, source, max(white, 1e-4), clip, Self.clipFadeStart,
                                                                 rows[0], rows[1], rows[2], Float(profile.x)]) ?? linear
        return faded.cropped(to: extent)
    }

    // MARK: - 工具

    /// 场景线性 P3 → 传感器通道的矩阵，按行拆成 3 个 CIVector 传给内核（内核里逐行点乘）。
    /// 没有矩阵 = 单位矩阵 = 按最大通道判断（以前的做法）
    static func sensorRows(_ sensor: simd_float3x3?) -> [CIVector] {
        let m = sensor ?? matrix_identity_float3x3
        return (0..<3).map { i in CIVector(x: CGFloat(m.columns.0[i]), y: CGFloat(m.columns.1[i]), z: CGFloat(m.columns.2[i])) }
    }

    /// 把一张已经渲染好的普通照片（显示参考）按取景框同样的参考曲线反推成近似场景线性数据（风格样张用）
    static func unrenderDisplay(_ img: CIImage) -> CIImage {
        let ref = ToneCurve.previewReference
        guard let k = KernelLibrary.kernels,
              let s = k.unrender.apply(extent: img.extent, arguments: [img, ref.c, ref.S, ref.G]) else { return img }
        return s
    }

    /// 色温：在线性空间对 R/B 做相反的增益，再按亮度归一（中灰亮度不变）
    /// 色温滑块（-1 冷 … 1 暖）与自动白平衡校正合成一组全局增益，亮度不变
    static func whiteBalanceGains(_ t: Float, auto: SIMD3<Float> = SIMD3<Float>(1, 1, 1)) -> CIVector {
        let r = exp2f(0.30 * t) * auto.x
        let g = auto.y
        let b = exp2f(-0.30 * t) * auto.z
        let n = 0.2289746 * r + 0.6917385 * g + 0.0792869 * b
        return CIVector(x: CGFloat(r / n), y: CGFloat(g / n), z: CGFloat(b / n))
    }

    /// Metal 内核加载失败时的简化处理（界面会显示红色警告，不会悄悄降级）
    private func fallback(scene: CIImage, look: LookParameters, frame: FrameParameters) -> PipelineOutput {
        let ev = frame.autoEV + frame.biasEV + look.exposureEV
        var img = scene.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: ev])
        // 原生版 LUT 需要 zsLogEncode 准备输入，内核加载失败时没法正确使用，这里不套
        if let lut = look.lut, lut.logDomain == nil, let enc = img.matchedFromWorkingSpace(to: ColorSpaces.sRGB) {
            if cubeKey != lut.key {
                cube.cubeDimension = Float(lut.dimension)
                cube.cubeData = lut.data
                cubeKey = lut.key
            }
            cube.inputImage = enc.applyingFilter("CIColorClamp")
            if let o = cube.outputImage, let lin = o.matchedToWorkingSpace(from: ColorSpaces.sRGB) {
                img = lin
            }
        }
        img = img.cropped(to: scene.extent)
        return PipelineOutput(image: img, statsImage: img)
    }
}
