import Foundation

/// 全局色调曲线（与 ZeroKernels.metal 中的 zs::toneCurve 完全一致）。
///
/// 在对数空间设计：y = softCap( G · Y'^c / (Y'^c + S) )，Y' 为黑点变换后的亮度（见 baseFlare）
/// - 对 log(Y) 而言这是一条 logistic S 曲线，处处无穷阶光滑，没有任何折点。
/// - c 是对比度（斜率），默认 1.25：温和的 S 形。
/// - 解析求 S、G，使得：中灰 0.18（场景）→ 0.18（显示线性，约 sRGB 118/255），
///   传感器白点 W → 预压缩值 1.08，经 softCap 后约 0.997（≈ 纯白）。
/// - softCap 是 tanh 软肩：0.9 以上渐进压向 1，C1 连续，不会出现死白硬切。
/// - 曲线只作用于亮度，颜色按比例保持（色相不偏），见 zsTone 内核。
struct ToneCurve {
    static let baseContrast: Float = 1.25
    static let capKnee: Float = 0.90
    static let whiteTarget: Float = 1.08

    // ---- 基础风格（用 MIT-Adobe FiveK 312 张 × 5 位修图师标定，见 README“基础影调与色彩”）----
    /// 黑点：场景线性上平滑扣掉一层“光晕底” Y' = Y²/(Y+f)·n，n 使中灰 0.18 仍对应 0.18。
    /// 只让深暗部更沉（Y ≫ f 时几乎不变），和 Lightroom 的“黑色”一样是全局操作。
    static let baseFlare: Float = 0.011
    /// 暗部、中间调的色度增益（只放大色度，色相、亮度不变）：
    /// k = 1 + A·(1 − smoothstep(0, end, e))·smoothstep(0, taper, e)，e 为输出亮度的 sRGB 编码值；
    /// 亮部（e ≥ end）不加；最深的黑（e < taper，约 L* 20 以下）逐渐少加，免得放大高 ISO 的彩色噪点。
    static let shadowChroma: Float = 0.97
    static let shadowChromaEnd: Float = 0.61
    static let shadowChromaTaper: Float = 0.25

    static func chromaGain(displayY yo: Float) -> Float {
        let e = ColorMath.linearToSRGB(min(max(yo, 0), 1))
        return 1 + shadowChroma * (1 - ColorMath.smoothstep(0, shadowChromaEnd, e))
                                * ColorMath.smoothstep(0, shadowChromaTaper, e)
    }

    let c: Float
    let S: Float
    let G: Float
    let white: Float
    let flare: Float
    /// 黑点归一化系数 (0.18 + f) / 0.18
    let flareNorm: Float

    init(contrast c0: Float, white w0: Float, midIn: Float = 0.18, midOut: Float = 0.18,
         flare f0: Float = ToneCurve.baseFlare) {
        let f = max(f0, 0)
        let n = (midIn + f) / midIn
        let c = min(max(c0, 0.6), 2.5)
        let A = powf(midIn, c)
        let o = midOut / ToneCurve.whiteTarget
        // 白点经过黑点变换后的位置
        let wf = f > 0 ? w0 * w0 / (w0 + f) * n : w0
        // 白点至少要比中灰高约 2.7 档，否则 S 无解（也不合理）
        let minWc = 1.6 * A / o
        let Wc = max(powf(max(wf, 1e-4), c), minWc)
        let S = A * Wc * (1 - o) / (o * Wc - A)
        self.c = c
        self.S = S
        self.white = powf(Wc, 1 / c)
        self.G = ToneCurve.whiteTarget * (Wc + S) / Wc
        self.flare = f
        self.flareNorm = n
    }

    /// 黑点变换（场景线性）
    @inline(__always) func applyFlare(_ Y: Float) -> Float {
        let y = max(Y, 0)
        return flare > 0 ? y * y / (y + flare) * flareNorm : y
    }

    /// 黑点变换的反函数
    @inline(__always) func removeFlare(_ Z: Float) -> Float {
        guard flare > 0 else { return Z }
        let z = max(Z, 0) / flareNorm
        return 0.5 * (z + sqrtf(z * z + 4 * z * flare))
    }

    /// 场景线性亮度 → 显示线性亮度
    func display(_ Y: Float) -> Float {
        let yc = powf(applyFlare(Y), c)
        return ToneCurve.softCap(G * yc / (yc + S))
    }

    /// 显示线性亮度 → 场景线性亮度（反函数）
    func scene(forDisplay y: Float) -> Float {
        let pre = ToneCurve.softCapInverse(min(max(y, 0), 0.9999))
        let F = min(pre / G, 0.99999)
        return removeFlare(powf(S * F / (1 - F), 1 / c))
    }

    /// sRGB 编码值（0–1）→ 场景线性亮度
    func scene(forEncoded e: Float) -> Float {
        scene(forDisplay: ColorMath.srgbToLinear(e))
    }

    /// 不经过 softCap 的反函数（取景框反推场景数据用，和 zsUnrender 一致）
    func sceneIgnoringCap(forDisplay y: Float) -> Float {
        let F = min(max(y / G, 0), 0.9995)
        return removeFlare(powf(S * F / (1 - F), 1 / c))
    }

    static func softCap(_ y: Float) -> Float {
        let k = capKnee
        if y <= k { return y }
        let r = 1 - k
        return k + r * tanhf((y - k) / r)
    }

    static func softCapInverse(_ y: Float) -> Float {
        let k = capKnee
        if y <= k { return y }
        let r = 1 - k
        let t = min((y - k) / r, 0.999999)
        return k + r * atanhf(t)
    }

    /// 对比度滑块（-1…1）→ 曲线指数 c
    static func contrastExponent(_ slider: Float) -> Float {
        baseContrast * (1 + 0.35 * slider)
    }

    // MARK: - 取景框参考曲线

    /// 把系统视频流视为“被这条曲线渲染过”的图像，用它的反函数反推近似场景线性数据。
    /// 系统 ISP 的真实曲线并不公开，这只是近似；剩余差异由“自动校准”补偿。
    /// 它描述的是苹果 ISP 的视频曲线，和本 App 的成片风格无关：固定为原来的参数、不带黑点。
    static let previewReference = ToneCurve(contrast: 1.25, white: 8, flare: 0)

    /// 视频流里的纯白（1.0）反推回场景后的数值，作为取景框的“传感器白点”。
    static let previewWhiteLevel: Float = previewReference.sceneIgnoringCap(forDisplay: 1.0)
}
