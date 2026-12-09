import CoreImage
import MetalKit
import SwiftUI

/// 取景框：不用 AVCaptureVideoPreviewLayer，而是用 MTKView + Core Image 自己画处理后的每一帧。
/// 显示层强制 SDR：CAMetalLayer.wantsExtendedDynamicRangeContent = false，色彩空间 sRGB。
struct PreviewMetalView: UIViewRepresentable {
    let mailbox: FrameMailbox
    let ciContext: CIContext

    func makeCoordinator() -> PreviewRenderer {
        PreviewRenderer(mailbox: mailbox, ciContext: ciContext)
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: GPU.device)
        view.framebufferOnly = false
        view.colorPixelFormat = .bgra8Unorm
        view.isOpaque = true
        view.backgroundColor = .black
        view.clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        // 按需绘制（苹果文档里的“显式绘制”模式）：相机来一帧才画一帧，不再每秒空转 60 次
        view.isPaused = true
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = true
        view.contentMode = .scaleAspectFit
        if let layer = view.layer as? CAMetalLayer {
            layer.colorspace = ColorSpaces.sRGB
            layer.wantsExtendedDynamicRangeContent = false
        }
        view.delegate = context.coordinator
        context.coordinator.attach(view)
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}

    static func dismantleUIView(_ uiView: MTKView, coordinator: PreviewRenderer) {
        coordinator.detach()
    }
}

/// 取景渲染器。平时相机来一帧画一帧；换镜头 / 点倍率按钮时做苹果相机那样的过渡：
/// 1. 把当前画面定格成一张图，在 0.28 秒内平滑缩放到目标视角（倍率按对数插值，和光学变焦的观感一致）；
/// 2. 相机重新配置期间（单帧 Bayer RAW 只能在单颗物理镜头上拍，换镜头必须重新配置）定格画面逐渐轻微模糊；
/// 3. 新镜头第一帧（来源和裁切都对得上）到达后 0.18 秒交叉淡入实时画面。
/// 过渡期间由 CADisplayLink 按屏幕刷新率驱动绘制；定格画面只渲染一次成纹理，不会每帧重跑整条处理链。
final class PreviewRenderer: NSObject, MTKViewDelegate {
    private let mailbox: FrameMailbox
    private let ciContext: CIContext
    private let commandQueue: MTLCommandQueue?
    private var lastVersion = -1
    private weak var view: MTKView?
    /// 已经排了一次绘制还没执行（合并多帧通知，避免主线程排队）
    private let pendingLock = NSLock()
    private var drawPending = false

    // 以下只在主线程访问
    private var lastShown: FrameMailbox.Frame?
    private var transition: Transition?
    private var displayLink: CADisplayLink?

    private struct Transition {
        var frozen: CIImage            // 定格画面（已按视图尺寸排好，视图坐标）
        var frozenSoft: CIImage        // 同一画面的模糊版（只在开始时渲染一次）
        var frozenSource: Int
        var start: CFTimeInterval
        var fromZoom: CGFloat
        var toZoom: CGFloat
        var waitsForLens: Bool
        var settled = false
        var expectedCrop: CGFloat = 1
        var settledAfterVersion = Int.max
        var incomingStart: CFTimeInterval?
    }

    private static let zoomDuration: CFTimeInterval = 0.28
    private static let fadeDuration: CFTimeInterval = 0.18
    private static let timeout: CFTimeInterval = 3

    init(mailbox: FrameMailbox, ciContext: CIContext) {
        self.mailbox = mailbox
        self.ciContext = ciContext
        self.commandQueue = GPU.device?.makeCommandQueue()
        super.init()
    }

    func attach(_ view: MTKView) {
        self.view = view
        mailbox.setOnNewFrame { [weak self] in self?.requestDraw() }
        mailbox.setOnTransition { [weak self] event in self?.handle(event) }
        requestDraw()
    }

    func detach() {
        mailbox.setOnNewFrame(nil)
        mailbox.setOnTransition(nil)
        stopDisplayLink()
        transition = nil
    }

    private func requestDraw() {
        pendingLock.lock()
        if drawPending {
            pendingLock.unlock()
            return
        }
        drawPending = true
        pendingLock.unlock()
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingLock.lock()
            self.drawPending = false
            self.pendingLock.unlock()
            // 过渡期间由 displayLink 驱动，不另外画
            if self.transition == nil { self.view?.draw() }
        }
    }

    // MARK: - 过渡

    private func handle(_ event: FrameMailbox.TransitionEvent) {
        let now = CACurrentMediaTime()
        switch event {
        case let .begin(fromZoom, toZoom, waitsForLens):
            if var t = transition {
                // 过渡还没结束又换了一次：从当前看到的倍率接着缩放
                t.fromZoom = currentZoom(t, now: now)
                t.toZoom = toZoom
                t.start = now
                t.waitsForLens = t.waitsForLens || waitsForLens
                t.settled = false
                t.incomingStart = nil
                transition = t
            } else {
                guard let shown = lastShown, let frozen = snapshot(), let soft = soften(frozen) else { return }
                transition = Transition(frozen: frozen, frozenSoft: soft, frozenSource: shown.source, start: now,
                                        fromZoom: max(fromZoom, 0.01), toZoom: max(toZoom, 0.01),
                                        waitsForLens: waitsForLens)
            }
            startDisplayLink()
        case let .settle(expectedCrop):
            guard var t = transition else { return }
            t.settled = true
            t.expectedCrop = expectedCrop
            t.settledAfterVersion = mailbox.latest()?.version ?? 0
            transition = t
        case .cancel:
            guard var t = transition else { return }
            t.settled = true
            t.waitsForLens = false
            t.expectedCrop = mailbox.latest()?.crop ?? 1
            t.settledAfterVersion = (mailbox.latest()?.version ?? 1) - 1
            transition = t
        }
    }

    private func currentZoom(_ t: Transition, now: CFTimeInterval) -> CGFloat {
        let p = min(max((now - t.start) / Self.zoomDuration, 0), 1)
        let e = CGFloat(1 - pow(1 - p, 3))   // 缓出
        return exp(log(t.fromZoom) + (log(t.toZoom) - log(t.fromZoom)) * e)
    }

    /// 新画面是否可以接上：相机换好之后、裁切倍数对得上（避免新镜头用旧裁切的那几帧闪一下）、
    /// 要等新镜头时来源必须变了
    private func accepts(_ f: FrameMailbox.Frame, _ t: Transition) -> Bool {
        guard t.settled, f.version > t.settledAfterVersion, abs(f.crop - t.expectedCrop) < 0.01 else { return false }
        return !t.waitsForLens || f.source != t.frozenSource
    }

    /// 把当前显示的画面渲染成一张纹理（视图坐标），之后的过渡只对这张图做缩放和淡入淡出
    private func snapshot() -> CIImage? {
        guard let view, let shown = lastShown else { return nil }
        return renderToTexture(fitted(shown.image, in: view.drawableSize), size: view.drawableSize)
    }

    /// 定格画面的模糊版：开始过渡时渲染一次。等相机期间在清晰版和模糊版之间淡入淡出，
    /// 不用每帧改变模糊半径（Core Image 每换一个半径都要重新构建模糊计算，过渡会一顿一顿）
    private func soften(_ image: CIImage) -> CIImage? {
        let size = image.extent.size
        let soft = image.clampedToExtent()
            .applyingGaussianBlur(sigma: 7 * Double(size.width) / 1200)
            .cropped(to: image.extent)
        return renderToTexture(soft, size: size)
    }

    private func renderToTexture(_ image: CIImage, size: CGSize) -> CIImage? {
        guard let device = GPU.device, let cb = commandQueue?.makeCommandBuffer(),
              size.width > 0, size.height > 0 else { return nil }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: Int(size.width),
                                                            height: Int(size.height), mipmapped: false)
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        let bounds = CGRect(origin: .zero, size: size)
        ciContext.render(image, to: tex, commandBuffer: cb, bounds: bounds, colorSpace: ColorSpaces.sRGB)
        cb.commit()
        guard let img = CIImage(mtlTexture: tex, options: [.colorSpace: ColorSpaces.sRGB]) else { return nil }
        let flipped = img.oriented(.downMirrored)
        return flipped.transformed(by: CGAffineTransform(translationX: -flipped.extent.minX,
                                                         y: -flipped.extent.minY))
    }

    /// 整体乘一个不透明度
    private static func fade(_ image: CIImage, _ alpha: CGFloat) -> CIImage {
        image.applyingFilter("CIColorMatrix", parameters: ["inputAVector": CIVector(x: 0, y: 0, z: 0, w: alpha)])
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick() {
        view?.draw()
    }

    // MARK: - 绘制

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lastVersion = -1
        requestDraw()
    }

    /// 等比缩放居中（只做双线性缩放，不做任何锐化），黑底
    private func fitted(_ image: CIImage, in size: CGSize) -> CIImage {
        let e = image.extent
        let bounds = CGRect(origin: .zero, size: size)
        let background = CIImage(color: CIColor.black).cropped(to: bounds)
        guard e.width > 0, e.height > 0 else { return background }
        let s = min(size.width / e.width, size.height / e.height)
        let tx = (size.width - e.width * s) / 2
        let ty = (size.height - e.height * s) / 2
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
        return image.transformed(by: t).composited(over: background)
    }

    func draw(in view: MTKView) {
        let size = view.drawableSize
        guard size.width > 0, size.height > 0 else { return }
        if transition != nil {
            drawTransition(in: view, size: size)
            return
        }
        guard let frame = mailbox.latest(), frame.version != lastVersion else { return }
        guard frame.image.extent.width > 0, frame.image.extent.height > 0 else { return }
        lastVersion = frame.version
        lastShown = frame
        present(fitted(frame.image, in: size), in: view, size: size)
    }

    private func present(_ image: CIImage, in view: MTKView, size: CGSize) {
        guard let drawable = view.currentDrawable,
              let commandBuffer = commandQueue?.makeCommandBuffer() else { return }
        ciContext.render(image, to: drawable.texture, commandBuffer: commandBuffer,
                         bounds: CGRect(origin: .zero, size: size), colorSpace: ColorSpaces.sRGB)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    private func drawTransition(in view: MTKView, size: CGSize) {
        guard var t = transition else { return }
        let now = CACurrentMediaTime()
        let bounds = CGRect(origin: .zero, size: size)
        let center = CGPoint(x: size.width / 2, y: size.height / 2)

        // 1. 定格画面：缩放到当前倍率
        let k = currentZoom(t, now: now) / t.fromZoom
        let scale = CGAffineTransform(translationX: -center.x, y: -center.y)
            .concatenating(CGAffineTransform(scaleX: k, y: k))
            .concatenating(CGAffineTransform(translationX: center.x, y: center.y))
        var frozen = t.frozen.transformed(by: scale)
        // 2. 等相机期间逐渐变柔（缩放动画快结束时才开始）：清晰版上叠加越来越不透明的模糊版
        let wait = min(max((now - t.start - Self.zoomDuration * 0.8) / 0.35, 0), 1)
        if wait > 0 {
            frozen = Self.fade(t.frozenSoft.transformed(by: scale), CGFloat(wait)).composited(over: frozen)
        }
        frozen = frozen.cropped(to: bounds)
        if k < 1 {
            // 往广角缩：四周露出来的地方用同一画面的模糊版放大铺满（不露黑边），略压暗
            let cover = t.frozenSoft
                .transformed(by: CGAffineTransform(translationX: -center.x, y: -center.y)
                    .concatenating(CGAffineTransform(scaleX: 1.15, y: 1.15))
                    .concatenating(CGAffineTransform(translationX: center.x, y: center.y)))
                .applyingFilter("CIColorMatrix", parameters: [
                    "inputRVector": CIVector(x: 0.85, y: 0, z: 0, w: 0),
                    "inputGVector": CIVector(x: 0, y: 0.85, z: 0, w: 0),
                    "inputBVector": CIVector(x: 0, y: 0, z: 0.85, w: 0)])
                .cropped(to: bounds)
            frozen = frozen.composited(over: cover)
        }

        // 3. 新画面到了就交叉淡入
        var output = frozen
        if let f = mailbox.latest(), t.incomingStart != nil || accepts(f, t) {
            if t.incomingStart == nil {
                // 缩放动画至少走完大半再淡入，避免一下跳过去
                t.incomingStart = max(now, t.start + Self.zoomDuration * 0.6)
            }
            let a = min(max((now - (t.incomingStart ?? now)) / Self.fadeDuration, 0), 1)
            if a > 0 {
                let live = fitted(f.image, in: size)
                output = Self.fade(live, CGFloat(a)).composited(over: frozen)
            }
            lastVersion = f.version
            lastShown = f
            if a >= 1 {
                transition = nil
                stopDisplayLink()
                present(fitted(f.image, in: size), in: view, size: size)
                return
            }
        } else if now - t.start > Self.timeout {
            // 相机迟迟没出新画面：不再等，回到实时画面
            transition = nil
            stopDisplayLink()
            lastVersion = -1
            requestDraw()
            return
        }
        transition = t
        present(output, in: view, size: size)
    }
}
