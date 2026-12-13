import AVKit
import CoreImage
import MetalKit
import SwiftUI

final class PreviewSurface {
    private let lock = NSLock()
    private var latest: CIImage?
    private var unstyled: CIImage?
    private var sensor = CGRect(x: 0, y: 0, width: 3, height: 4)

    var sensorExtent: CGRect {
        lock.lock()
        defer { lock.unlock() }
        return sensor
    }

    func submit(_ frame: CIImage, sensor: CGRect, unstyled: CIImage) {
        lock.lock()
        latest = frame
        self.unstyled = unstyled
        self.sensor = sensor
        lock.unlock()
    }

    func comparisonFrame() -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        return unstyled
    }

    func take() -> CIImage? {
        lock.lock()
        defer { lock.unlock() }
        let frame = latest
        latest = nil
        return frame
    }
}

struct Finder: UIViewRepresentable {
    let surface: PreviewSurface
    let hardwareShutterEnabled: Bool
    let shutter: () -> Void
    let tap: (CGPoint) -> Void
    let hold: (CGPoint) -> Void

    func makeCoordinator() -> Display { Display(surface: surface, shutter: shutter, tap: tap, hold: hold) }

    func makeUIView(context: Context) -> MTKView {
        let renderer = context.coordinator
        let view = MTKView(frame: .zero, device: renderer.device)
        view.layer.isOpaque = true
        view.framebufferOnly = false
        view.preferredFramesPerSecond = 30
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColorMake(0, 0, 0, 1)
        (view.layer as? CAMetalLayer)?.colorspace = Imaging.display
        view.delegate = renderer
        let focus = UITapGestureRecognizer(target: renderer, action: #selector(Display.onTap(_:)))
        let meter = UILongPressGestureRecognizer(target: renderer, action: #selector(Display.onHold(_:)))
        focus.require(toFail: meter)
        view.addGestureRecognizer(focus)
        view.addGestureRecognizer(meter)
        if #available(iOS 17.2, *) {
            let interaction = AVCaptureEventInteraction { [weak renderer] event in
                if event.phase == .ended { renderer?.shutter() }
            }
            interaction.isEnabled = hardwareShutterEnabled
            view.addInteraction(interaction)
        }
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        context.coordinator.shutter = shutter
        context.coordinator.tap = tap
        context.coordinator.hold = hold
        if #available(iOS 17.2, *) {
            view.interactions.compactMap { $0 as? AVCaptureEventInteraction }.first?.isEnabled = hardwareShutterEnabled
        }
    }

    final class Display: NSObject, MTKViewDelegate {
        let device = MTLCreateSystemDefaultDevice()
        private lazy var imaging = Imaging(device: device)
        private lazy var commands = device?.makeCommandQueue()
        private let surface: PreviewSurface
        private let inFlight = DispatchSemaphore(value: 2)
        var shutter: () -> Void
        var tap: (CGPoint) -> Void
        var hold: (CGPoint) -> Void

        init(surface: PreviewSurface, shutter: @escaping () -> Void, tap: @escaping (CGPoint) -> Void, hold: @escaping (CGPoint) -> Void) {
            self.surface = surface
            self.shutter = shutter
            self.tap = tap
            self.hold = hold
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

        func draw(in view: MTKView) {
            guard inFlight.wait(timeout: .now()) == .success else { return }
            guard let image = surface.take(), let drawable = view.currentDrawable,
                  let command = commands?.makeCommandBuffer() else {
                inFlight.signal()
                return
            }
            let size = view.drawableSize
            let scale = max(size.width / image.extent.width, size.height / image.extent.height)
            let scaled = image.transformed(by: .init(scaleX: scale, y: scale))
            let positioned = scaled.transformed(by: .init(translationX: (size.width - scaled.extent.width) / 2,
                                                           y: (size.height - scaled.extent.height) / 2))
            imaging.context.render(positioned, to: drawable.texture, commandBuffer: command,
                                   bounds: CGRect(origin: .zero, size: size), colorSpace: Imaging.display)
            command.present(drawable)
            command.addCompletedHandler { [inFlight] _ in inFlight.signal() }
            command.commit()
        }

        private func point(_ gesture: UIGestureRecognizer) -> CGPoint? {
            guard let view = gesture.view, view.bounds.width > 0, view.bounds.height > 0 else { return nil }
            let point = gesture.location(in: view)
            return CGPoint(x: point.x / view.bounds.width, y: point.y / view.bounds.height)
        }

        @objc func onTap(_ gesture: UITapGestureRecognizer) {
            if let point = point(gesture) { tap(point) }
        }

        @objc func onHold(_ gesture: UILongPressGestureRecognizer) {
            if gesture.state == .began, let point = point(gesture) { hold(point) }
        }
    }
}
