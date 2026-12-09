import CoreImage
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
    var grain: Float = 0          // 0…1
    var grainSize: Float = 1      // 0.5…2
    var halation: Float = 0       // 0…1
    var vignette: Float = 0       // 0…1
    var exposureEV: Float = 0     // -2…2
    var contrast: Float = 0       // -1…1
    var saturation: Float = 0     // -1…1
    var temperature: Float = 0    // -1（冷）…1（暖）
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
///  1. 场景线性：色温增益 × 全局曝光 × 光学暗角             （zsSceneGrade）
///  2. 光晕：平滑阈值提取高光 → 三级高斯模糊 → 红橙色叠加      （zsHalationMask / zsHalationAdd）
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
    private let blur1 = CIFilter.gaussianBlur()
    private let blur2 = CIFilter.gaussianBlur()
    private let blur3 = CIFilter.gaussianBlur()
    private let cube = CIFilter.colorCube()
    private var cubeKey: String?
    private let domainFilter = CIFilter.colorMatrix()
    private let curves: CIFilter? = CIFilter(name: "CIColorCurves")
    private var curvesValue: CalibrationCurve?
    /// 按颜色校准（3D LUT），有按颜色校准数据的镜头用它代替上面的 CIColorCurves
    private let calibrationCube: CIFilter? = CIFilter(name: "CIColorCubeWithColorSpace")
    private var cubeValue: CalibrationCurve?

    static let halationTint = CIVector(x: 1.0, y: 0.40, z: 0.16)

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
        var img = k.grade.apply(
            extent: extent,
            roiCallback: roi,
            arguments: [scene,
                        Self.whiteBalanceGains(look.temperature, auto: frame.wbGains),
                        gain,
                        CIVector(x: extent.midX, y: extent.midY),
                        Float(1 / max(halfDiag, 1)),
                        look.vignette]
        ) ?? scene

        // 2. 光晕
        if look.halation > 0.001 {
            img = applyHalation(img, kernels: k, curve: curve, amount: look.halation, extent: extent)
        }

        let sat: Float = look.saturation >= 0 ? 1 + 0.6 * look.saturation : 1 + look.saturation
        if let lut = look.lut, let logDomain = lut.logDomain {
            // 3+4. 原生版：影调曲线和胶片颜色都在 LUT 里，直接吃场景线性数据（不经过 zsTone）
            img = applyNativeLUT(img, lut: lut, logDomain: logDomain, kernels: k, extent: extent,
                                 contrastK: 1 + 0.35 * look.contrast, saturation: sat,
                                 clipLevel: frame.whiteLevel * gain)
        } else {
            // 3. 全局色调
            img = k.tone.apply(
                extent: extent,
                arguments: [img, curve.c, curve.S, curve.G, ToneCurve.capKnee, sat, Float(0.80), Float(0.35)]
            ) ?? img

            // 4. LUT
            if let lut = look.lut {
                img = applyLUT(img, lut: lut, kernels: k, extent: extent)
            }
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
                arguments: [img, look.grain, cell, frame.seed, CIVector(x: extent.minX, y: extent.minY)]
            ) ?? img
        }

        // 6. 输出色域
        img = k.gamut.apply(
            extent: extent,
            arguments: [img, frame.outputGamut == .sRGB ? Float(1) : Float(0), Float(0.90)]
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
            cube.setValue(img, forKey: kCIInputImageKey)
            if let o = cube.outputImage { img = o.cropped(to: extent) }
        } else if let cal = frame.calibration, !cal.isIdentity, let curves {
            if curvesValue != cal {
                curves.setValue(cal.curvesData(), forKey: "inputCurvesData")
                curves.setValue(CIVector(x: 0, y: 1), forKey: "inputCurvesDomain")
                curves.setValue(ColorSpaces.sRGB, forKey: "inputColorSpace")
                curvesValue = cal
            }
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

    // MARK: - 光晕

    private func applyHalation(_ img: CIImage, kernels k: ZSKernels, curve: ToneCurve,
                               amount: Float, extent: CGRect) -> CIImage {
        // 阈值跟随色调曲线：显示亮度约 80%（sRGB 编码）以上才算“真正的高光”，过渡 1.3 档
        let lo = log2f(max(curve.scene(forEncoded: 0.80), 1e-4))
        let hi = lo + 1.3
        guard let mask = k.halationMask.apply(extent: extent, arguments: [img, lo, hi]) else { return img }
        let L = Float(max(extent.width, extent.height))
        let clamped = mask.clampedToExtent()

        blur1.inputImage = clamped
        blur1.radius = 0.0035 * L
        blur2.inputImage = clamped
        blur2.radius = 0.010 * L
        blur3.inputImage = clamped
        blur3.radius = 0.028 * L
        guard let b1 = blur1.outputImage?.cropped(to: extent),
              let b2 = blur2.outputImage?.cropped(to: extent),
              let b3 = blur3.outputImage?.cropped(to: extent) else { return img }

        return k.halationAdd.apply(
            extent: extent,
            arguments: [img, b1, b2, b3, Self.halationTint, amount * 1.2]
        ) ?? img
    }

    // MARK: - LUT

    private func applyLUT(_ img: CIImage, lut: BakedLUT, kernels k: ZSKernels, extent: CGRect) -> CIImage {
        // 先在线性空间把颜色平滑映射进 sRGB 色域，避免 LUT 输入端被硬裁切造成色相偏移
        guard let safe = k.gamut.apply(extent: extent, arguments: [img, Float(1), Float(0.85)]),
              var encoded = safe.matchedFromWorkingSpace(to: ColorSpaces.sRGB) else { return img }

        if lut.hasCustomDomain {
            let span = lut.domainMax - lut.domainMin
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
        cube.inputImage = encoded
        guard let out = cube.outputImage,
              let linear = out.matchedToWorkingSpace(from: ColorSpaces.sRGB) else { return img }
        return linear.cropped(to: extent)
    }

    private func applyNativeLUT(_ img: CIImage, lut: BakedLUT, logDomain: SIMD2<Float>, kernels k: ZSKernels,
                                extent: CGRect, contrastK: Float, saturation: Float, clipLevel: Float) -> CIImage {
        let clip = max(clipLevel, 1e-4)
        guard let encoded = k.logEncode.apply(
            extent: extent,
            arguments: [img, logDomain.x, logDomain.y - logDomain.x, contrastK, saturation, clip]
        ) else { return img }
        if cubeKey != lut.key {
            cube.cubeDimension = Float(lut.dimension)
            cube.cubeData = lut.data
            cubeKey = lut.key
        }
        cube.inputImage = encoded
        guard let out = cube.outputImage,
              let linear = out.matchedToWorkingSpace(from: ColorSpaces.sRGB) else { return img }
        let faded = k.clipFade.apply(extent: extent, arguments: [linear.cropped(to: extent), img, clip]) ?? linear
        return faded.cropped(to: extent)
    }

    // MARK: - 工具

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
