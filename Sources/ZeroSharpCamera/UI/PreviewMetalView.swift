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
        view.preferredFramesPerSecond = 60
        view.isPaused = false
        view.enableSetNeedsDisplay = false
        view.autoResizeDrawable = true
        view.contentMode = .scaleAspectFit
        if let layer = view.layer as? CAMetalLayer {
            layer.colorspace = ColorSpaces.sRGB
            layer.wantsExtendedDynamicRangeContent = false
        }
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ uiView: MTKView, context: Context) {}
}

final class PreviewRenderer: NSObject, MTKViewDelegate {
    private let mailbox: FrameMailbox
    private let ciContext: CIContext
    private let commandQueue: MTLCommandQueue?
    private var lastVersion = -1

    init(mailbox: FrameMailbox, ciContext: CIContext) {
        self.mailbox = mailbox
        self.ciContext = ciContext
        self.commandQueue = GPU.device?.makeCommandQueue()
        super.init()
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        lastVersion = -1
    }

    func draw(in view: MTKView) {
        guard let frame = mailbox.latest(), frame.version != lastVersion else { return }
        guard let drawable = view.currentDrawable,
              let commandBuffer = commandQueue?.makeCommandBuffer() else { return }
        lastVersion = frame.version

        let size = view.drawableSize
        let e = frame.image.extent
        guard e.width > 0, e.height > 0, size.width > 0, size.height > 0 else { return }
        // 等比缩放居中（只做双线性缩放，不做任何锐化）
        let s = min(size.width / e.width, size.height / e.height)
        let tx = (size.width - e.width * s) / 2
        let ty = (size.height - e.height * s) / 2
        let t = CGAffineTransform(translationX: -e.minX, y: -e.minY)
            .concatenating(CGAffineTransform(scaleX: s, y: s))
            .concatenating(CGAffineTransform(translationX: tx, y: ty))
        let bounds = CGRect(origin: .zero, size: size)
        let background = CIImage(color: CIColor.black).cropped(to: bounds)
        let image = frame.image.transformed(by: t).composited(over: background)

        ciContext.render(image, to: drawable.texture, commandBuffer: commandBuffer,
                         bounds: bounds, colorSpace: ColorSpaces.sRGB)
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
