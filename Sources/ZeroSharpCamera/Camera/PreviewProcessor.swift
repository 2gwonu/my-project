import CoreImage
import CoreVideo
import Foundation

/// 取景框当前的处理状态（由界面推送，视频线程读取）
struct PreviewState {
    var look = LookParameters()
    var biasEV: Float = 0
    var crop: CGFloat = 1
    var autoBrightness = true
    var wbStrength: Float = 0.7
    /// 固定的白平衡校正（锁定 / 预设 / 手动时）；nil = 自动计算
    var wbFixed: SIMD3<Float>? = nil
    var grainEnabled = true
    var calibration: CalibrationCurve? = nil
}

/// 视频线程与显示线程之间交换“最新一帧”的信箱
final class FrameMailbox {
    struct Frame {
        let image: CIImage
        let version: Int
    }

    private let lock = NSLock()
    private var image: CIImage?
    private var version = 0

    func put(_ newImage: CIImage) {
        lock.lock()
        image = newImage
        version &+= 1
        lock.unlock()
    }

    func latest() -> Frame? {
        lock.lock()
        defer { lock.unlock() }
        guard let image else { return nil }
        return Frame(image: image, version: version)
    }

    func clear() {
        lock.lock()
        image = nil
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
    private let lock = NSLock()
    private var state = PreviewState()
    private var needsEVReset = false
    private var latestStats: ImageStats?
    private var publishedWB = SIMD3<Float>(1, 1, 1)

    // 以下只在视频队列访问
    private var frameIndex: UInt64 = 0
    private var smoothedEV: Float = 0
    private var smoothedWB = SIMD3<Float>(1, 1, 1)
    private var hasEV = false

    var onHistogram: (@Sendable ([Float]) -> Void)?
    var onThumbnailSource: (@Sendable (CIImage, FrameParameters) -> Void)?

    init(context: CIContext) {
        self.context = context
    }

    func update(_ newState: PreviewState) {
        lock.lock()
        state = newState
        lock.unlock()
    }

    func resetAutoExposure() {
        lock.lock()
        needsEVReset = true
        lock.unlock()
    }

    /// 取景框当前正在用的白平衡校正（“锁定”时把它一起锁住）
    var currentWBCorrection: SIMD3<Float> {
        lock.lock()
        defer { lock.unlock() }
        return publishedWB
    }

    /// 按下快门那一刻的取景统计（未套校准曲线、未加颗粒）
    var currentStats: ImageStats? {
        lock.lock()
        defer { lock.unlock() }
        return latestStats
    }

    func process(pixelBuffer: CVPixelBuffer) {
        lock.lock()
        let st = state
        let reset = needsEVReset
        needsEVReset = false
        lock.unlock()
        if reset { hasEV = false }

        frameIndex &+= 1

        // 视频流是 sRGB（activeColorSpace = .sRGB），Core Image 会线性化并转到工作空间
        var img = CIImage(cvPixelBuffer: pixelBuffer, options: [.colorSpace: ColorSpaces.sRGB])
        img = img.oriented(.right)   // 后置摄像头、竖屏
        img = RAWDeveloper.centerCrop(img, factor: st.crop)
        let extent = img.extent

        // 反推近似场景线性数据
        let ref = ToneCurve.previewReference
        var scene = img
        if let k = KernelLibrary.kernels,
           let s = k.unrender.apply(extent: extent, arguments: [img, ref.c, ref.S, ref.G]) {
            scene = s
        }

        // 自动亮度（与成片同一算法），时间上平滑，避免闪烁
        let autoWB = st.wbFixed == nil && st.wbStrength > 0.001
        if (st.autoBrightness || autoWB) && (frameIndex % 4 == 0 || !hasEV) {
            if let samples = Readback.rgbaFloat(scene, maxSide: 96, context: context) {
                if st.autoBrightness,
                   let ev = AutoExposure.compute(rgba: samples.values, whiteLevel: ToneCurve.previewWhiteLevel,
                                                 contrast: ToneCurve.contrastExponent(st.look.contrast)) {
                    smoothedEV = hasEV ? smoothedEV + 0.3 * (ev - smoothedEV) : ev
                }
                // 自动白平衡校正（与成片同一算法），时间平滑得比亮度更慢，移动镜头时颜色不会忽闪
                if autoWB {
                    let wb = AutoWhiteBalance.compute(rgba: samples.values, whiteLevel: ToneCurve.previewWhiteLevel,
                                                      strength: st.wbStrength)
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
        publishedWB = smoothedWB
        lock.unlock()

        let frame = FrameParameters(autoEV: st.autoBrightness ? smoothedEV : 0,
                                    biasEV: st.biasEV,
                                    whiteLevel: ToneCurve.previewWhiteLevel,
                                    outputGamut: .sRGB,
                                    grainEnabled: st.grainEnabled,
                                    seed: Float(frameIndex % 65_536),
                                    dither: true,
                                    calibration: st.calibration,
                                    wbGains: smoothedWB)
        let out = pipeline.process(scene: scene, look: st.look, frame: frame)
        mailbox.put(out.image)

        // 统计（约 5 次/秒）：校准用的“未校准取景帧”，以及显示用的直方图
        if frameIndex % 6 == 0 {
            if let pre = Readback.rgba8(out.statsImage, maxSide: 128, context: context, colorSpace: ColorSpaces.sRGB) {
                let s = ImageStats.compute(rgba8: pre.bytes)
                lock.lock()
                latestStats = s
                lock.unlock()
            }
            if let onHistogram,
               let post = Readback.rgba8(out.image, maxSide: 128, context: context, colorSpace: ColorSpaces.sRGB) {
                onHistogram(ImageStats.compute(rgba8: post.bytes).displayBins(64))
            }
        }

        // 风格列表的实时小预览（约 2 次/秒）：把小尺寸场景数据拷贝出来，交给缩略图渲染器
        if frameIndex % 15 == 0, let cb = onThumbnailSource,
           let tiny = Readback.rgbaFloat(scene, maxSide: 220, context: context) {
            let data = tiny.values.withUnsafeBufferPointer { Data(buffer: $0) }
            let source = CIImage(bitmapData: data, bytesPerRow: tiny.width * 16,
                                 size: CGSize(width: tiny.width, height: tiny.height),
                                 format: .RGBAf, colorSpace: ColorSpaces.linearP3)
            var f = frame
            f.grainEnabled = false
            f.dither = false
            cb(source, f)
        }
    }
}

/// 风格列表小预览渲染（独立队列、独立的处理链实例）
final class ThumbnailRenderer {
    private let queue = DispatchQueue(label: "zs.thumbnails", qos: .utility)
    private let context = GPU.makeContext()
    private let pipeline = ImagePipeline()
    private let lock = NSLock()
    private var busy = false

    func render(source: CIImage, frame: FrameParameters, looks: [(String, LookParameters)],
                completion: @escaping @Sendable ([String: CGImage]) -> Void) {
        lock.lock()
        if busy { lock.unlock(); return }
        busy = true
        lock.unlock()

        queue.async { [self] in
            var result: [String: CGImage] = [:]
            for (id, look) in looks {
                let out = pipeline.process(scene: source, look: look, frame: frame)
                if let cg = context.createCGImage(out.image, from: out.image.extent,
                                                  format: .RGBA8, colorSpace: ColorSpaces.sRGB) {
                    result[id] = cg
                }
            }
            lock.lock()
            busy = false
            lock.unlock()
            completion(result)
        }
    }
}
