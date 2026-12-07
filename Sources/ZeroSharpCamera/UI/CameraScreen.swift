import SwiftUI
import UIKit

struct CameraScreen: View {
    @ObservedObject var model: CameraViewModel
    @ObservedObject var settings: AppSettings

    @State private var showAdjust = false
    @State private var showStyles = false
    @State private var showSettings = false
    @State private var showViewer = false
    @State private var focusPoint: CGPoint?
    @State private var focusToken = 0
    @State private var dragStartBias: Float?
    @State private var panel: ControlPanel?
    @State private var pinchStartZoom: CGFloat?

    /// 取景框底部弹出的控制面板
    enum ControlPanel { case exposure, whiteBalance }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            switch model.phase {
            case .denied:
                PermissionView()
            case .failed(let message):
                MessageView(icon: "exclamationmark.triangle", text: message)
            default:
                cameraUI
            }
        }
        .task { model.start() }
        .sheet(isPresented: $showAdjust) {
            StyleAdjustPanel(style: model.selectedStyle, adjustments: $model.adjustments) {
                model.resetAdjustments()
            }
            .presentationDetents([.fraction(0.42), .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .fraction(0.42)))
            .presentationBackground(.ultraThinMaterial)
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(model: model, settings: settings)
                .preferredColorScheme(.dark)
                // 设置页挡住取景框时暂停取景处理（相机不停，关掉设置立刻有画面）
                .onAppear { model.previewPaused = true }
                .onDisappear { model.previewPaused = false }
        }
        .fullScreenCover(isPresented: $showViewer) {
            PhotoViewerView(model: model)
                .preferredColorScheme(.dark)
        }
        // 看照片时相机整个停掉（省电、不发热），回来再启动
        .onChange(of: showViewer) { _, open in model.viewerOpen = open }
        // 风格缩略图只在抽屉打开时渲染
        .onChange(of: showStyles) { _, open in model.thumbnailsWanted = open }
    }

    // MARK: - 主界面

    private var cameraUI: some View {
        VStack(spacing: 0) {
            // 顶栏放在取景框上面（不再盖在画面上），取景框整体下移，和系统相机的布局一致
            topBar
            GeometryReader { geo in
                let width = min(geo.size.width, geo.size.height * 3 / 4)
                let height = width * 4 / 3
                ZStack {
                    previewArea(size: CGSize(width: width, height: height))
                }
                .frame(width: width, height: height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            currentStyleButton
                .padding(.top, 10)

            bottomBar
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 10)
        }
        .overlay(alignment: .top) { toastView }
        // 音量键拍照（iOS 17.2 起苹果提供的 AVCaptureEventInteraction，和系统相机一样）
        .background(HardwareShutter { takePhoto() })
        .overlay(alignment: .bottom) {
            if showStyles {
                StyleDrawer(model: model, isOpen: $showStyles) { showAdjust = true }
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: showStyles)
    }

    /// 取景框下方：显示当前风格，点一下打开风格抽屉
    private var currentStyleButton: some View {
        Button {
            showStyles.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "camera.filters")
                    .font(.system(size: 14, weight: .medium))
                Text(model.selectedStyle.title)
                    .font(.system(size: 15, weight: .semibold))
                Text(model.selectedStyle.subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(Color.white.opacity(0.55))
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .bold))
                    .foregroundStyle(Color.white.opacity(0.6))
            }
            .lineLimit(1)
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Color.white.opacity(0.1), in: Capsule())
        }
    }

    private func previewArea(size: CGSize) -> some View {
        ZStack {
            PreviewMetalView(mailbox: model.camera.preview.mailbox, ciContext: model.previewContext)
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .gesture(
                    SpatialTapGesture()
                        .onEnded { value in
                            let p = CGPoint(x: value.location.x / size.width, y: value.location.y / size.height)
                            model.focus(atNormalized: p)
                            focusPoint = value.location
                            focusToken += 1
                        }
                )
                .simultaneousGesture(
                    // 双指缩放：连续变焦，松手后自动换到最合适的镜头
                    MagnifyGesture()
                        .onChanged { value in
                            if pinchStartZoom == nil { pinchStartZoom = model.zoom }
                            model.setZoom((pinchStartZoom ?? 1) * value.magnification, interactive: true)
                        }
                        .onEnded { _ in
                            pinchStartZoom = nil
                            model.endZoomGesture()
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .onChanged { value in
                            // 在取景框上下滑动调整曝光补偿（双指缩放时不调）
                            guard pinchStartZoom == nil else { return }
                            if dragStartBias == nil { dragStartBias = model.exposureBias }
                            let start = dragStartBias ?? 0
                            let delta = Float(-value.translation.height / 220)
                            let v = min(max(start + delta, model.biasRange.lowerBound), model.biasRange.upperBound)
                            model.exposureBias = (v * 10).rounded() / 10
                        }
                        .onEnded { _ in dragStartBias = nil }
                )

            if settings.showGrid {
                GridOverlay()
            }

            if model.shutterFlash {
                Color.black.opacity(0.6).allowsHitTesting(false)
            }

            // 换镜头时保留最后一帧并加一层模糊（和系统相机一样），不再黑屏转圈
            if model.lensSwitching {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .environment(\.colorScheme, .dark)
                    .opacity(0.85)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if model.phase == .preparing {
                ProgressView().tint(.white).allowsHitTesting(false)
            }

            if let message = model.interruption {
                VStack(spacing: 10) {
                    Image(systemName: "pause.circle").font(.system(size: 34, weight: .light))
                    Text(message)
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding(20)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .environment(\.colorScheme, .dark)
                .padding(30)
                .allowsHitTesting(false)
            }

            if let p = focusPoint {
                FocusIndicator(token: focusToken)
                    .position(p)
                    .allowsHitTesting(false)
            }

            VStack {
                if let err = model.kernelError {
                    Text(err)
                        .font(.caption)
                        .padding(8)
                        .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 8))
                        .padding(.horizontal, 12)
                }
                HStack {
                    if settings.showHistogram && !model.histogram.isEmpty {
                        HistogramView(bins: model.histogram)
                    }
                    Spacer()
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                Spacer()
                Group {
                    switch panel {
                    case .some(.exposure): ExposurePanel(model: model)
                    case .some(.whiteBalance): WhiteBalancePanel(model: model, settings: settings)
                    case .none: EmptyView()
                    }
                }
                .padding(.bottom, 8)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                lensSelector
                    .padding(.bottom, 10)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
        .animation(.easeInOut(duration: 0.2), value: model.lensSwitching)
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            // 按苹果人机界面指南：可点区域至少 44×44pt
            Button { showSettings = true } label: {
                Image(systemName: "gearshape").font(.system(size: 18, weight: .medium))
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("设置")
            Button { settings.showHistogram.toggle() } label: {
                Image(systemName: settings.showHistogram ? "chart.bar.fill" : "chart.bar")
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(settings.showHistogram ? "隐藏直方图" : "显示直方图")
            Text(model.captureBadge)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(model.rawIsProRAW ? Color.orange.opacity(0.85) : Color.white.opacity(0.18),
                            in: RoundedRectangle(cornerRadius: 5))
            Spacer()
            panelChip(.whiteBalance, label: "WB", value: model.wbBadge, changed: model.wbChoice != .auto)
            panelChip(.exposure, label: "EV", value: String(format: "%+.1f", model.exposureBias),
                      changed: model.exposureBias != 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 48)
    }

    /// 顶栏的“白平衡 / 曝光”按钮：点一下在取景框底部打开对应面板，再点收起
    private func panelChip(_ target: ControlPanel, label: String, value: String, changed: Bool) -> some View {
        let open = panel == target
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            withAnimation(.easeOut(duration: 0.2)) { panel = open ? nil : target }
        } label: {
            HStack(spacing: 5) {
                Text(label)
                    .font(.system(size: 10, weight: .heavy))
                    // 高光保护正在压暗时，EV 两个字变橙色
                    .foregroundStyle(open ? Color.black.opacity(0.6)
                                     : (target == .exposure && model.highlightBias < -0.05
                                        ? Color.orange : Color.white.opacity(0.55)))
                Text(value)
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                    .lineLimit(1)
            }
            .foregroundStyle(open ? Color.black : (changed ? Color.yellow : Color.white))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(open ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(target == .whiteBalance ? "白平衡 \(value)" : "曝光补偿 \(value)")
    }

    private var lensSelector: some View {
        HStack(spacing: 10) {
            ForEach(model.lenses) { lens in
                let selected = model.isActive(lens)
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.easeOut(duration: 0.15)) { model.selectLens(lens) }
                } label: {
                    Text(model.lensButtonLabel(lens))
                        .font(.system(size: 12, weight: .bold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(selected ? Color.yellow : Color.white)
                        .frame(width: selected ? 40 : 32, height: selected ? 40 : 32)
                        .background(.black.opacity(0.45), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(lens.label) 倍")
            }
        }
        .padding(.horizontal, 4)
        .background(.black.opacity(0.2), in: Capsule())
    }

    private var bottomBar: some View {
        HStack {
            Button { showViewer = true } label: {
                ZStack {
                    if let thumb = model.lastThumbnail {
                        Image(uiImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        Color.white.opacity(0.08)
                    }
                    if model.processingCount > 0 {
                        Color.black.opacity(0.4)
                        ProgressView().tint(.white)
                    }
                }
                .frame(width: 54, height: 54)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.3), lineWidth: 1))
            }
            .disabled(model.recentAssetIDs.isEmpty && model.lastThumbnail == nil)

            Spacer()

            ShutterButton(enabled: model.phase == .ready && !model.lensSwitching && model.interruption == nil) {
                takePhoto()
            }
            .accessibilityLabel("拍照")

            Spacer()

            Button { showStyles.toggle() } label: {
                Image(systemName: "camera.filters")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(showStyles ? Color.yellow : Color.white)
                    .frame(width: 54, height: 54)
                    .background(Color.white.opacity(0.1), in: Circle())
            }
        }
    }

    private func takePhoto() {
        guard model.canShoot else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        model.shutter()
    }

    @ViewBuilder
    private var toastView: some View {
        if let toast = model.toast {
            Text(toast)
                .font(.footnote)
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.black.opacity(0.75), in: Capsule())
                .padding(.top, 60)
                .padding(.horizontal, 20)
                .transition(.opacity)
                .allowsHitTesting(false)
        }
    }
}

struct ShutterButton: View {
    let enabled: Bool
    let action: () -> Void
    @State private var pressed = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                Circle().fill(.white).frame(width: 64, height: 64)
                    .scaleEffect(pressed ? 0.9 : 1)
            }
        }
        .buttonStyle(PressStyle(pressed: $pressed))
        .opacity(enabled ? 1 : 0.4)
        .disabled(!enabled)
    }
}

private struct PressStyle: ButtonStyle {
    @Binding var pressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, newValue in
                pressed = newValue
            }
    }
}

struct FocusIndicator: View {
    let token: Int
    @State private var visible = true
    @State private var scale: CGFloat = 1.4

    var body: some View {
        RoundedRectangle(cornerRadius: 4)
            .stroke(Color.yellow, lineWidth: 1.5)
            .frame(width: 72, height: 72)
            .scaleEffect(scale)
            .opacity(visible ? 1 : 0)
            .onAppear { animate() }
            .onChange(of: token) { _, _ in animate() }
    }

    private func animate() {
        visible = true
        scale = 1.4
        withAnimation(.easeOut(duration: 0.2)) { scale = 1 }
        withAnimation(.easeIn(duration: 0.4).delay(1.2)) { visible = false }
    }
}

struct PermissionView: View {
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.fill").font(.system(size: 40))
            Text("需要相机权限").font(.title3.bold())
            Text("请到「设置 → 隐私与安全性 → 相机」中允许零锐化相机使用相机。")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button("打开设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .foregroundStyle(.white)
        .padding(32)
    }
}

struct MessageView: View {
    let icon: String
    let text: String

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: icon).font(.system(size: 36))
            Text(text).multilineTextAlignment(.center)
        }
        .foregroundStyle(.white)
        .padding(32)
    }
}
