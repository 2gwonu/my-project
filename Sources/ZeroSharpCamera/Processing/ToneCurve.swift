import Foundation

/// 全局色调曲线（与 ZeroKernels.metal 中的 zs::toneCurve 完全一致）。
///
/// 在对数空间设计：y = softCap( G · Y^c / (Y^c + S) )
/// - 对 log(Y) 而言这是一条 logistic S 曲线，处处无穷阶光滑，没有任何折点。
/// - c 是对比度（斜率），默认 1.25：温和的 S 形。
/// - 解析求 S、G，使得：中灰 0.18（场景）→ 0.18（显示线性，约 sRGB 118/255），
///   传感器白点 W → 预压缩值 1.08，经 softCap 后约 0.990（≈ 纯白）。
/// - softCap 是 tanh 软肩：0.87 以上渐进压向 1，C1 连续，不会出现死白硬切。
/// - 曲线只作用于亮度，颜色按比例保持（色相不偏），见 zsTone 内核。
struct ToneCurve {
    static let baseContrast: Float = 1.25
    static let capKnee: Float = 0.87
    static let whiteTarget: Float = 1.08

    let c: Float
    let S: Float
    let G: Float
    let white: Float

    init(contrast c0: Float, white w0: Float, midIn: Float = 0.18, midOut: Float = 0.18) {
        let c = min(max(c0, 0.6), 2.5)
        let A = powf(midIn, c)
        let o = midOut / ToneCurve.whiteTarget
        // 白点至少要比中灰高约 2.7 档，否则 S 无解（也不合理）
        let minWc = 1.6 * A / o
        let Wc = max(powf(max(w0, 1e-4), c), minWc)
        let S = A * Wc * (1 - o) / (o * Wc - A)
        self.c = c
        self.S = S
        self.white = powf(Wc, 1 / c)
        self.G = ToneCurve.whiteTarget * (Wc + S) / Wc
    }

    /// 场景线性亮度 → 显示线性亮度
    func display(_ Y: Float) -> Float {
        let yc = powf(max(Y, 0), c)
        return ToneCurve.softCap(G * yc / (yc + S))
    }

    /// 显示线性亮度 → 场景线性亮度（反函数）
    func scene(forDisplay y: Float) -> Float {
        let pre = ToneCurve.softCapInverse(min(max(y, 0), 0.9999))
        let F = min(pre / G, 0.99999)
        return powf(S * F / (1 - F), 1 / c)
    }

    /// sRGB 编码值（0–1）→ 场景线性亮度
    func scene(forEncoded e: Float) -> Float {
        scene(forDisplay: ColorMath.srgbToLinear(e))
    }

    /// 不经过 softCap 的反函数（取景框反推场景数据用，和 zsUnrender 一致）
    func sceneIgnoringCap(forDisplay y: Float) -> Float {
        let F = min(max(y / G, 0), 0.9995)
        return powf(S * F / (1 - F), 1 / c)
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
    static let previewReference = ToneCurve(contrast: baseContrast, white: 8)

    /// 视频流里的纯白（1.0）反推回场景后的数值，作为取景框的“传感器白点”。
    static let previewWhiteLevel: Float = previewReference.sceneIgnoringCap(forDisplay: 1.0)
}
