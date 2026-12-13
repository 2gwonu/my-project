import CoreImage
import CoreVideo
import Foundation

/// 相机队列一次发布，取景和快门都从这里读取同一组曝光参数。
struct CameraMetering: Equatable {
    let lens: LensKind
    let automatic: Bool
    let biasEV: Float
    let reserve: Float
    let protect: Bool

    init(lens: LensKind, mode: LiveMetering, userEV: Float, reserve: Float, protect: Bool) {
        self.lens = lens.physical
        automatic = mode.automatic
        biasEV = mode.pipelineBias(userEV)
        self.reserve = mode.automatic ? reserve : 0
        self.protect = mode.automatic && protect
    }
}

/// 取景框当前的处理状态（由界面推送，视频线程读取）
struct PreviewState {
    var lens: LensKind = .wide
    var look = LookParameters()
    var crop: CGFloat = 1
    var aspect: FrameAspect = .r4x3
    var wbStrength: Float = 0.7
    /// 固定的白平衡校正（锁定 / 预设 / 手动时）；nil = 自动计算
    var wbFixed: SIMD3<Float>? = nil
    var grainEnabled = true
    var calibration: CalibrationCurve? = nil
    /// 按光线强弱的曝光修正（暗处取景视频被系统额外提亮时用）
    var exposureOffsets: ExposureOffsetTable? = nil
    /// 显示直方图（不显示就不计算）
    var showHistogram = true
    /// 风格抽屉打开着（只有这时才渲染风格缩略图）
    var wantsThumbnails = false
    /// 取景框被完全挡住（设置页）：暂停处理
    var paused = false
    /// 取景框显示斑马纹（过曝警告）
    var zebra = false
    /// 峰值对焦（手动对焦时）
    var peaking = false
    /// 当前镜头最近一张 DNG 的颜色矩阵：取景框和成片用同样的“快过曝”判断（见 SensorHeadroom）
    var sensorColor: DNGColorInfo? = nil
}

/// 视频线程与显示线程之间交换“最新一帧”的信箱
final class FrameMailbox {
    struct Frame {
        let image: CIImage
        let version: Int
        /// 来自哪颗镜头（设备对象的标识），换镜头过渡用来认出新镜头的第一帧
        let source: Int
        /// 这一帧用的中心裁切倍数
        let crop: CGFloat
    }

    /// 换镜头 / 换倍率的过渡请求（主线程发出，取景渲染器在主线程处理）
    enum TransitionEvent {
        /// 开始过渡：画面从 fromZoom 平滑缩放到 toZoom；waitsForLens = 要等新镜头的画面
        case begin(fromZoom: CGFloat, toZoom: CGFloat, waitsForLens: Bool)
        /// 相机已经换好、取景参数已更新：之后裁切倍数等于 expectedCrop 的帧就是新画面
        case settle(expectedCrop: CGFloat)
        /// 换镜头失败：直接回到实时画面
        case cancel
    }

    private let lock = NSLock()
    private var frame: Frame?
    private var version = 0
    private var onNewFrame: (() -> Void)?
    private var onTransition: ((TransitionEvent) -> Void)?

    /// 有新帧时通知显示层（显示层按需绘制，不空转）
    func setOnNewFrame(_ handler: (() -> Void)?) {
        lock.lock()
        onNewFrame = handler
        lock.unlock()
    }

    func setOnTransition(_ handler: ((TransitionEvent) -> Void)?) {
        lock.lock()
        onTransition = handler
        lock.unlock()
    }

    /// 只在主线程调用
    func send(_ event: TransitionEvent) {
        lock.lock()
        let handler = onTransition
        lock.unlock()
        handler?(event)
    }

    func put(_ newImage: CIImage, source: Int, crop: CGFloat) {
        lock.lock()
        version &+= 1
        frame = Frame(image: newImage, version: version, source: source, crop: crop)
        let notify = onNewFrame
        lock.unlock()
        notify?()
    }

    func latest() -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        return frame
    }

    func clear() {
        lock.lock()
        frame = nil
        version &+= 1
        lock.unlock()
    }
}

/// 每一帧取景画面的处理：和成片走同一条 ImagePipeline（曝光、曲线、高光滚降、LUT、光晕、暗角、颗粒）。
/// 运行在视频队列上；滤镜链和内核全部复用，不会每帧重新创建。
final class PreviewProcessor {
    let context: CIContext
    let mailbox = FrameMailbox()

    private let pipeline = ImagePipeline()
    /// 分析小图用的处理链（独立实例）
    private let analysisPipeline = ImagePipeline()
    private let lock = NSLock()
    private var state = PreviewState()
    private var needsEVReset = false
    private var latestStats: ImageStats?
    private var publishedWB = SIMD3<Float>(1, 1, 1)
    private var sceneKelvin: (lens: LensKind, value: Float)?
    private var metering: CameraMetering?
    private var statsKey: Float?

    // 以下只在视频队列访问
    private var frameIndex: UInt64 = 0
    private var smoothedEV: Float = 0
    private var smoothedWB = SIMD3<Float>(1, 1, 1)
    private var hasEV = false

    var onHistogram: (@Sendable ([Float]) -> Void)?
    var onThumbnailSource: (@Sendable (CIImage, FrameParameters) -> Void)?
    /// 高光测量结果（视频队列上回调，约 5 次/秒）
    var onHighlightMeasurement: (@Sendable (HighlightMeasurement, CameraMetering) -> Void)?

    init(context: CIContext) {
        self.context = context
    }

    func update(_ newState: PreviewState) {
        lock.lock()
        if state.lens != newState.lens {
            resetLocked()
        }
        if state.aspect != newState.aspect || state.crop != newState.crop {
            latestStats = nil
            if state.aspect != newState.aspect { needsEVReset = true }
        }
        state = newState
        lock.unlock()
    }

    /// 系统自动白平衡当前测得的光源色温（任意线程调用）
    func setSceneKelvin(_ k: Float, lens: LensKind) {
        lock.lock()
        sceneKelvin = (lens, k)
        lock.unlock()
    }

    func setMetering(_ next: CameraMetering) {
        lock.lock()
        defer { lock.unlock() }
        guard metering != next else { return }
        if metering?.lens != next.lens || metering?.automatic != next.automatic {
            resetLocked()
        }
        latestStats = nil
        statsKey = nil
        metering = next
    }

    func resetAutoExposure() {
        lock.lock()
        resetLocked()
        lock.unlock()
    }

    private func resetLocked() {
        needsEVReset = true
        latestExposureKey = nil
        latestStats = nil
        publishedWB = SIMD3(repeating: 1)
    }

    /// 取景框当前正在用的白平衡校正（“锁定”时把它一起锁住）
    var currentWBCorrection: SIMD3<Float> {
        lock.lock()
        defer { lock.unlock() }
        return publishedWB
    }

    /// 校准统计和光线档位必须来自同一分析帧。
    func calibrationSample(for meter: CameraMetering, crop: CGFloat, aspect: FrameAspect) -> (ImageStats?, Float?) {
        lock.lock()
        defer { lock.unlock() }
        guard !needsEVReset, metering == meter, state.lens == meter.lens,
              state.crop == crop, state.aspect == aspect, let latestStats else { return (nil, nil) }
        return (latestStats, statsKey)
    }

    private var latestExposureKey: Float?
    private var smoothedOffset: Float = 0

    /// 最新一帧的光线档位（见 ExposureOffsetTable）
    var currentExposureKey: Float? {
        lock.lock()
        defer { lock.unlock() }
        return latestExposureKey
    }

    /// 自动亮度，按“场景”记（= 视频画面需要的增益 + log2(这一帧的 ISO × 快门)）。
    /// 相机自己改曝光时，下一帧立刻按新的 ISO × 快门反向补偿，取景框亮度不会先跳一下再慢慢回来。
    private var smoothedSceneEV: Float = 0
    private var lastAnalysis: TimeInterval = 0
    private var lastFrameLogE: Float?
    private var lastFrameISO: Float?
    private var analysisCount = 0

    /// - Parameters:
    ///   - exposureKey: 光线档位（暗处曝光修正用）
    ///   - frameExposure: 这一帧的 ISO × 快门时间（秒）；没有时按不变处理
    ///   - frameEV100: 这一帧的 EV100（快门、ISO、光圈）；自动亮度用它判断场景本来有多亮
    func process(pixelBuffer: CVPixelBuffer, exposureKey: Float? = nil, frameExposure: Float? = nil,
                 frameEV100: Float? = nil, frameISO: Float? = nil, source: Int = 0, upright: Bool = false, lens: LensKind? = nil) {
        lock.lock()
        let st = state
        // 设备与界面切换异步完成。不能把旧镜头的帧套上新镜头的色彩矩阵或计入校准。
        guard let meter = metering, meter.lens == st.lens, lens == nil || lens == st.lens else {
            lock.unlock()
            return
        }
        let reset = needsEVReset
        let kelvin = sceneKelvin?.lens == st.lens ? sceneKelvin?.value : nil
        let offset = meter.reserve
        needsEVReset = false
        if let exposureKey { latestExposureKey = exposureKey }
        lock.unlock()
        if reset {
            hasEV = false
            lastFrameISO = nil
            lastFrameLogE = nil
            smoothedOffset = 0
            smoothedWB = SIMD3(repeating: 1)
            smoothedSceneEV = 0
        }
        // 取景框被设置页完全挡住时不处理（相机仍在运行，回来时立刻有画面）
        if st.paused { return }

        frameIndex &+= 1

        // 视频流是 sRGB（activeColorSpace = .sRGB），Core Image 会线性化并转到工作空间
        var img = CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: ColorSpaces.sRGB])
        // 后置：传感器原始方向 → 转成竖屏；前置：系统已经转成竖屏（含镜像设置），不再转
        if !upright { img = img.oriented(.right) }
        img = RAWDeveloper.centerCrop(img, factor: st.crop)
        let extent = img.extent

        // 反推近似场景线性数据
        // 热压力较大时只缩小实时显示分支。测光、峰值对焦、斑马纹和 RAW 保持原始输入。
        let thermal = ProcessInfo.processInfo.thermalState
        let limit: CGFloat = thermal == .critical ? 720 : 960
        let reduced = !st.peaking && (thermal == .serious || thermal == .critical)
            && max(extent.width, extent.height) > limit
        let live = reduced ? Readback.downscaled(img, maxSide: limit).image : img
        let scene = unrender(live, extent: live.extent)

        // ── 分析分支（约 6 次/秒，专业相机的常见做法）──
        // 先在视频图上缩小到 240 像素（只是采样），再反推场景线性、读回一张小图：
        // 自动亮度、自动白平衡、取景校准统计、直方图、风格缩略图全部用这一张小图，
        // 不再为了统计把整条处理链在全分辨率上额外渲染。
        var analysis: (image: CIImage, values: [Float])?
        // 个别帧拿不到 ISO × 快门时沿用上一帧（不能当成 0，否则那一帧会突然亮/暗好几档）
        let frameLogE = frameExposure.map { log2f(max($0, 1e-9)) } ?? lastFrameLogE ?? 0
        lastFrameLogE = frameLogE
        // 按时间而不是按帧数分析（约 6 次/秒）：暗处帧率降低时自动亮度也不会变慢
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastAnalysis >= 0.16 || !hasEV {
            lastAnalysis = now
            analysisCount &+= 1
            // 只分析最后会保留的画面，保留全幅预览供遮罩和对焦使用。
            let d = Readback.downscaled(st.aspect.crop(img), maxSide: Self.analysisSize)
            // 高光测量：直接看相机视频流（8 位 sRGB）里有多少像素到顶
            if meter.protect, let cb = onHighlightMeasurement,
               let video = Readback.rgba8(d.image, maxSide: Self.analysisSize, context: context,
                                          colorSpace: ColorSpaces.sRGB),
               let m = HighlightMeasurement.measure(rgba8: video.bytes) {
                cb(m, meter)
            }
            let smallScene = unrender(d.image, extent: CGRect(x: 0, y: 0, width: d.width, height: d.height))
            if let samples = Readback.rgbaFloat(smallScene, maxSide: Self.analysisSize, context: context) {
                let data = samples.values.withUnsafeBufferPointer { Data(buffer: $0) }
                let source = CIImage(bitmapData: data, bytesPerRow: samples.width * 16,
                                     size: CGSize(width: samples.width, height: samples.height),
                                     format: .RGBAf, colorSpace: ColorSpaces.linearP3)
                analysis = (source, samples.values)

                // 自动亮度（与成片同一算法），时间上平滑，避免闪烁。
                if meter.automatic, let ev = AutoExposure.compute(rgba: samples.values, width: samples.width, height: samples.height,
                                                 whiteLevel: ToneCurve.previewWhiteLevel,
                                                 contrast: ToneCurve.contrastExponent(st.look.contrast),
                                                 frameEV100: frameEV100, captureOffset: offset, iso: frameISO,
                                                 protectBrightAreas: meter.protect) {
                    let sceneEV = ev + frameLogE
                    smoothedSceneEV = hasEV ? smoothedSceneEV + 0.4 * (sceneEV - smoothedSceneEV) : sceneEV
                }
                // 自动白平衡校正（与成片同一算法），时间平滑得比亮度更慢，移动镜头时颜色不会忽闪
                if st.wbFixed == nil && st.wbStrength > 0.001 {
                    let wb = AutoWhiteBalance.compute(rgba: samples.values, whiteLevel: ToneCurve.previewWhiteLevel,
                                                      strength: st.wbStrength, sceneKelvin: kelvin)
                    smoothedWB = hasEV ? smoothedWB + 0.18 * (wb - smoothedWB) : wb
                }
                hasEV = true
            }
        }
        if let fixed = st.wbFixed {
            smoothedWB = fixed
        } else if st.wbStrength <= 0.001 {
            smoothedWB = SIMD3<Float>(1, 1, 1)
        }
        lock.lock()
        if state.lens == st.lens && !needsEVReset { publishedWB = smoothedWB }
        lock.unlock()

        // 暗处曝光修正（平滑过渡，光线变化时取景框不会跳）
        let targetOffset = exposureKey.flatMap { st.exposureOffsets?.value(at: $0) } ?? 0
        smoothedOffset += 0.15 * (targetOffset - smoothedOffset)
        // 和成片的自动亮度同一个范围（-3…+5 EV），任何情况下都不会超出
        smoothedEV = min(max(smoothedSceneEV - frameLogE, -3), 5)
        let correction = meter.automatic
            ? LiveMetering.correction(candidate: smoothedEV, baseline: 0, reserve: offset, userEV: meter.biasEV,
                                      frameEV100: frameEV100) + smoothedOffset
            : 0
        var frame = FrameParameters(autoEV: correction,
                                    biasEV: meter.biasEV,
                                    whiteLevel: ToneCurve.previewWhiteLevel,
                                    outputGamut: .sRGB,
                                    grainEnabled: st.grainEnabled,
                                    seed: 37, // 静止画面不让颗粒和抖动每帧闪动，成片仍逐张随机
                                    dither: true,
                                    calibration: meter.automatic ? st.calibration : nil,
                                    wbGains: smoothedWB)
        // 很暗处颜色淡出：和成片同一规则（按这一帧的 ISO）
        if let iso = frameISO ?? lastFrameISO { frame.darkChromaFade = LowLight.fade(iso: iso); lastFrameISO = iso }
        // 和成片同样按传感器通道判断“快过曝”（色温用系统自动白平衡测得的值）
        frame.sensorMatrix = st.sensorColor.flatMap { SensorHeadroom.matrix(info: $0, temperature: kelvin ?? 5500) }
        // 取景画面只是一份“处理配方”，真正的 GPU 渲染只在显示时做一次
        let out = pipeline.process(scene: scene, look: st.look, frame: frame)
        var shown = out.image
        if reduced {
            let scale = extent.width / live.extent.width
            shown = shown.clampedToExtent().transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                .cropped(to: extent)
        }
        // 斑马纹：相机视频里到顶（≈ RAW 过曝）的地方画斜纹，只显示、不进照片
        if st.zebra, let zebra = KernelLibrary.kernels?.zebra {
            let phase = Float(frameIndex % 64) / 32
            if let z = zebra.apply(extent: extent, roiCallback: { _, r in r },
                                   arguments: [shown, img, Float(0.93), phase]) {
                shown = z
            }
        }
        // 峰值对焦：清晰的边缘描红，只显示、不进照片
        if st.peaking, let peaking = KernelLibrary.kernels?.peaking {
            let video = img.clampedToExtent()
            if let p = peaking.apply(extent: extent,
                                     roiCallback: { index, r in index == 1 ? r.insetBy(dx: -2, dy: -2) : r },
                                     arguments: [shown, video, Float(0.075), CIVector(x: 1, y: 0.1, z: 0.1, w: 1)]) {
                shown = p
            }
        }
        lock.lock()
        let current = !needsEVReset && metering == meter && state.lens == st.lens
        lock.unlock()
        guard current else { return }
        mailbox.put(shown, source: source, crop: st.crop)

        guard let analysis else { return }
        // 小图走同一条处理链（不加颗粒、不抖动）：校准统计 + 直方图
        var small = frame
        small.grainEnabled = false
        small.dither = false
        let so = analysisPipeline.process(scene: analysis.image, look: st.look, frame: small)
        if let pre = Readback.rgba8(so.statsImage, maxSide: Self.analysisSize, context: context,
                                    colorSpace: ColorSpaces.sRGB) {
            let s = ImageStats.compute(rgba8: pre.bytes, width: pre.width, height: pre.height)
            lock.lock()
            if !needsEVReset && metering == meter && state.lens == st.lens && state.aspect == st.aspect && state.crop == st.crop {
                latestStats = s
                statsKey = exposureKey
            }
            lock.unlock()
        }
        if st.showHistogram, let onHistogram,
           let post = Readback.rgba8(so.image, maxSide: Self.analysisSize, context: context,
                                     colorSpace: ColorSpaces.sRGB) {
            onHistogram(ImageStats.compute(rgba8: post.bytes).displayBins(64))
        }

        // 风格缩略图：只在风格抽屉打开时更新（约 1 次/秒）
        if st.wantsThumbnails, analysisCount % 6 == 0, let cb = onThumbnailSource {
            var f = frame
            f.grainEnabled = false
            f.dither = false
            f.calibration = nil
            cb(analysis.image, f)
        }
    }

    /// 分析小图的长边像素
    static let analysisSize: CGFloat = 240

    private func unrender(_ img: CIImage, extent: CGRect) -> CIImage {
        let ref = ToneCurve.previewReference
        if let k = KernelLibrary.kernels,
           let s = k.unrender.apply(extent: extent, arguments: [img, ref.c, ref.S, ref.G]) {
            return s
        }
        return img
    }
}

/// 风格抽屉的样张渲染（独立队列、独立的处理链实例）。
/// 忙的时候新请求不会丢：只保留最新的一个，当前这批渲染完马上接着渲染它。
final class ThumbnailRenderer {
    struct Job {
        let key: String
        let source: CIImage
        let frame: FrameParameters
        let look: LookParameters
    }

    private let queue = DispatchQueue(label: "zs.thumbnails", qos: .userInitiated)
    private let context = GPU.makeContext()
    private let pipeline = ImagePipeline()
    private let lock = NSLock()
    private var busy = false
    private var pending: (jobs: [Job], completion: @Sendable ([String: CGImage]) -> Void)?

    func render(_ jobs: [Job], completion: @escaping @Sendable ([String: CGImage]) -> Void) {
        lock.lock()
        if busy {
            pending = (jobs, completion)
            lock.unlock()
            return
        }
        busy = true
        lock.unlock()
        run(jobs, completion)
    }

    private func run(_ jobs: [Job], _ completion: @escaping @Sendable ([String: CGImage]) -> Void) {
        queue.async { [self] in
            var result: [String: CGImage] = [:]
            for job in jobs {
                let out = pipeline.process(scene: job.source, look: job.look, frame: job.frame)
                if let cg = context.createCGImage(out.image, from: out.image.extent,
                                                  format: .RGBA8, colorSpace: ColorSpaces.sRGB) {
                    result[job.key] = cg
                }
            }
            completion(result)
            lock.lock()
            if let next = pending {
                pending = nil
                lock.unlock()
                run(next.jobs, next.completion)
            } else {
                busy = false
                lock.unlock()
            }
        }
    }
}
