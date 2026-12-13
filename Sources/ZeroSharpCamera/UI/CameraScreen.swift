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
    @State private var meteringPoint: CGPoint?
    @State private var dragStartBias: Float?
    @State private var panel: ControlPanel?
    @State private var pinchStartZoom: CGFloat?
    /// 手指按下的位置（长按测光用：SwiftUI 的长按手势不带位置）
    @State private var touchDown: CGPoint?
    /// 长按已经触发：松手时不要再当成点按
    @State private var longPressFired = false
    @StateObject private var motion = MotionMonitor()

    /// 取景框底部弹出的控制面板
    enum ControlPanel { case exposure, whiteBalance, manual }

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
        .onAppear { motion.start() }
        .onDisappear { motion.stop() }
        .sheet(isPresented: $showAdjust) {
            StyleAdjustPanel(style: model.selectedStyle, nativeFilm: model.settings.nativeFilm, adjustments: $model.adjustments) {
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
        .onChange(of: showViewer) { _, open in
            model.viewerOpen = open
            if open { motion.stop() } else { motion.start() }
        }
        // 风格样张只在抽屉打开时渲染（打开那一刻定格一次，不实时刷新）
        .onChange(of: showStyles) { _, open in model.setDrawerOpen(open) }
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

            // 实时读数：ISO / 快门 / 光圈（专业相机的做法，一眼看出现在的曝光）
            // 点读数（ISO / 快门）打开手动对焦 / ISO / 快门面板
            ReadoutBar(readout: model.readout, spotMetering: model.spotMetering, highlightBias: model.highlightBias,
                       guardActive: model.highlightGuardActive,
                       manual: model.manualExposureActive || model.manualFocusOn,
                       manualOpen: panel == .manual,
                       onCancelSpot: { model.resetMetering() },
                       onTap: {
                           UISelectionFeedbackGenerator().selectionChanged()
                           withAnimation(.easeOut(duration: 0.2)) { panel = panel == .manual ? nil : .manual }
                       })
                .padding(.top, 6)

            exposureControls
            bottomBar
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
        }
        .overlay(alignment: .top) { toastView }
        // 音量键拍照（iOS 17.2 起苹果提供的 AVCaptureEventInteraction，和系统相机一样）
        .background(HardwareShutter { takePhoto() })
        // 定时自拍倒计时中切走（看照片、打开设置）就取消
        .onChange(of: showViewer) { _, open in if open { model.cancelSelfTimer() } }
        .onChange(of: showSettings) { _, open in if open { model.cancelSelfTimer() } }
        .onChange(of: panel) { _, p in model.manualPanelOpen = p == .manual }
        .onChange(of: model.spotMetering) { _, active in
            if !active { meteringPoint = nil }
        }
        .overlay(alignment: .bottom) {
            if showStyles {
                StyleDrawer(model: model, isOpen: $showStyles) { showAdjust = true }
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: showStyles)
    }

    private var currentStyleButton: some View {
        Button {
            showStyles.toggle()
        } label: {
            VStack(alignment: .trailing, spacing: 4) {
                Image(systemName: "camera.filters")
                    .font(.system(size: 18, weight: .medium))
                Text(model.selectedStyle.title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.trailing)
            }
            .foregroundStyle(showStyles ? Color.yellow : .white)
            .frame(width: 88, height: 52, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("风格，\(model.selectedStyle.title)")
    }

    /// 画幅按钮：4:3 → 3:2 → 16:9 → 1:1
    private var aspectButton: some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            settings.aspect = settings.aspect.next
        } label: {
            Text(settings.aspect.rawValue)
                .font(.system(size: 12, weight: .bold).monospacedDigit())
                .foregroundStyle(settings.aspect == .r4x3 ? Color.white : Color.yellow)
                .rotationEffect(.degrees(motion.uiAngle))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("画幅 \(settings.aspect.rawValue)")
    }

    /// 定时自拍：关 → 3 秒 → 10 秒
    private var timerButton: some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            settings.selfTimer = settings.selfTimer == 0 ? 3 : (settings.selfTimer == 3 ? 10 : 0)
            if settings.selfTimer == 0 { model.cancelSelfTimer() }
        } label: {
            HStack(spacing: 2) {
                Image(systemName: "timer").font(.system(size: 14, weight: .medium))
                if settings.selfTimer > 0 {
                    Text("\(settings.selfTimer)s").font(.system(size: 11, weight: .bold).monospacedDigit())
                }
            }
            .foregroundStyle(settings.selfTimer > 0 ? Color.yellow : Color.white)
            .rotationEffect(.degrees(motion.uiAngle))
            .frame(width: 44, height: 44)
            .background(Color.white.opacity(0.1), in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(settings.selfTimer > 0 ? "定时 \(settings.selfTimer) 秒" : "定时关")
    }

    private func previewArea(size: CGSize) -> some View {
        ZStack {
            PreviewMetalView(mailbox: model.camera.preview.mailbox, ciContext: model.previewContext)
                .frame(width: size.width, height: size.height)
                .contentShape(Rectangle())
                .gesture(
                    // 点按 = 只对焦（测光不变）
                    SpatialTapGesture()
                        .onEnded { value in
                            if longPressFired {
                                longPressFired = false
                                return
                            }
                            // 手动对焦时点画面不对焦
                            guard !model.manualFocusOn else { return }
                            let p = CGPoint(x: value.location.x / size.width, y: value.location.y / size.height)
                            model.focus(atNormalized: p, meter: false)
                            focusPoint = value.location
                            focusToken += 1
                        }
                )
                .simultaneousGesture(
                    // 记录按下的位置
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if touchDown == nil { touchDown = value.startLocation }
                        }
                        .onEnded { _ in
                            touchDown = nil
                            // 松手后稍等再清掉“长按已触发”：同一次松手如果还被识别成点按，先被它挡掉；
                            // 如果点按没被识别，也不会挡住下一次正常的点按
                            if longPressFired {
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { longPressFired = false }
                            }
                        }
                )
                .simultaneousGesture(
                    // 长按 = 对焦 + 以这一点测光
                    LongPressGesture(minimumDuration: 0.45, maximumDistance: 10)
                        .onEnded { _ in
                            guard let loc = touchDown else { return }
                            // 对焦、测光都是手动：长按没有可做的
                            let canMeter = !model.manualExposureActive && !model.exposureLocked
                            guard canMeter || !model.manualFocusOn else { return }
                            longPressFired = true
                            let p = CGPoint(x: loc.x / size.width, y: loc.y / size.height)
                            model.focus(atNormalized: p, meter: canMeter)
                            if canMeter {
                                meteringPoint = p
                                UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                            } else {
                                focusPoint = loc
                                focusToken += 1
                            }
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
                            // 全手动曝光时补偿不起作用
                            guard pinchStartZoom == nil, !model.exposureLocked, !(model.manualISO != nil && model.manualShutter != nil) else { return }
                            if dragStartBias == nil { dragStartBias = model.exposureBias }
                            let start = dragStartBias ?? 0
                            let delta = Float(-value.translation.height / 220)
                            let v = min(max(start + delta, model.biasRange.lowerBound), model.biasRange.upperBound)
                            model.exposureBias = (v * 10).rounded() / 10
                        }
                        .onEnded { _ in dragStartBias = nil }
                )

            AspectMask(aspect: settings.aspect)

            if settings.showGrid {
                // 网格画在画幅以内
                let r = settings.aspect.rect(in: size)
                GridOverlay()
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
                    .allowsHitTesting(false)
            }

            if model.countdown > 0 {
                CountdownOverlay(seconds: model.countdown)
            }

            if settings.showLevel {
                LevelIndicator(level: motion.level)
            }

            if model.shutterFlash {
                Color.black.opacity(0.6).allowsHitTesting(false)
            }

            // 换镜头的过渡（定格画面平滑缩放 → 轻微模糊 → 新画面淡入）在取景渲染器里做，见 PreviewRenderer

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

            if model.spotMetering, let point = meteringPoint {
                Image(systemName: "scope")
                    .font(.system(size: 38, weight: .light))
                    .foregroundStyle(.yellow)
                    .shadow(color: .black.opacity(0.7), radius: 2)
                    .position(x: point.x * size.width, y: point.y * size.height)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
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
                HStack(alignment: .top) {
                    if settings.showHistogram && !model.histogram.isEmpty {
                        HistogramView(bins: model.histogram)
                    }
                    Spacer()
                    if model.macroActive || model.macroAvailable {
                        macroButton
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 10)
                Spacer()
                Group {
                    switch panel {
                    case .some(.exposure): ExposurePanel(model: model).disabled(model.exposureLocked)
                    case .some(.whiteBalance): WhiteBalancePanel(model: model, settings: settings)
                    case .some(.manual): ManualPanel(model: model, settings: settings)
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

    /// 微距按钮：主摄太近对不上焦时出现（白色），点一下换超广角微距（黄色），再点换回
    private var macroButton: some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            if model.macroActive { model.exitMacro() } else { model.enterMacro() }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "camera.macro")
                Text("微距")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(model.macroActive ? Color.black : Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(model.macroActive ? Color.yellow : Color.black.opacity(0.5), in: Capsule())
            .rotationEffect(.degrees(motion.uiAngle))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.macroActive ? "退出微距" : "打开微距")
    }

    private var topBar: some View {
        HStack(spacing: 2) {
            Button { showSettings = true } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 17, weight: .medium))
                    .rotationEffect(.degrees(motion.uiAngle))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("设置")
            Text(model.captureBadge)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(model.rawIsProRAW ? Color.orange.opacity(0.85) : Color.white.opacity(0.18),
                            in: RoundedRectangle(cornerRadius: 5))
            if model.chartMode {
                // 色卡校准模式：点一下退出
                Button { model.chartMode = false } label: {
                    Text("色卡 \(model.chartShots)/\(CameraViewModel.chartTarget) ✕")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                        .foregroundStyle(.black)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.yellow, in: RoundedRectangle(cornerRadius: 5))
                        .frame(height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("退出色卡校准")
            }
            Spacer(minLength: 0)
            Button { settings.showHistogram.toggle() } label: {
                Image(systemName: settings.showHistogram ? "chart.bar.fill" : "chart.bar")
                    .font(.system(size: 15, weight: .medium))
                    .rotationEffect(.degrees(motion.uiAngle))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(settings.showHistogram ? "隐藏直方图" : "显示直方图")
            aspectButton
            timerButton
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
    }

    private var exposureControls: some View {
        HStack(spacing: 10) {
            panelChip(.whiteBalance, label: "WB", value: model.wbBadge, changed: model.wbChoice != .auto)
            Button {
                model.toggleExposureLock()
            } label: {
                Image(systemName: model.exposureLocked ? "lock.fill" : "lock.open")
                    .foregroundStyle(model.exposureLocked ? Color.yellow : Color.white.opacity(0.65))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(model.manualExposureActive || model.lensSwitching)
            .accessibilityLabel(model.exposureLocked ? "解除曝光锁定" : "锁定曝光")
            panelChip(.exposure, label: "EV", value: String(format: "%+.1f", model.exposureBias),
                      changed: model.exposureBias != 0)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
    }

    /// 在快门上方打开对应的取景控制面板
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
                                     : (target == .exposure && model.highlightGuardActive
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
            // 前置只有一颗镜头：只留翻转按钮
            ForEach(model.isFront ? [] : model.lenses) { lens in
                let selected = model.isActive(lens)
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    withAnimation(.easeOut(duration: 0.15)) { model.selectLens(lens) }
                } label: {
                    Text(model.lensButtonLabel(lens))
                        .font(.system(size: selected ? 13 : 11, weight: .bold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(selected ? Color.yellow : Color.white)
                        .rotationEffect(.degrees(motion.uiAngle))
                        .frame(width: selected ? 38 : 30, height: selected ? 38 : 30)
                        .background(Color.black.opacity(selected ? 0.55 : 0.35), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(lens.label) 倍")
            }
            if model.frontAvailable {
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    model.flipCamera()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(model.isFront ? Color.yellow : Color.white)
                        .rotationEffect(.degrees(motion.uiAngle))
                        .frame(width: 30, height: 30)
                        .background(Color.black.opacity(0.35), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.lensSwitching || model.phase != .ready)
                .accessibilityLabel(model.isFront ? "切换到后置摄像头" : "切换到前置摄像头")
            }
        }
        .padding(.horizontal, 4)
        // 毛玻璃底：亮的画面（天空、白墙）上也看得清
        .background(.ultraThinMaterial, in: Capsule())
        .environment(\.colorScheme, .dark)
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: model.zoom)
    }

    private var bottomBar: some View {
        ZStack {
            HStack {
                Button { showViewer = true } label: {
                    ZStack {
                        if let thumb = model.lastThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Image(systemName: "photo")
                                .font(.system(size: 18))
                                .foregroundStyle(.white.opacity(0.6))
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.white.opacity(0.08))
                        }
                        if model.processingCount > 0 {
                            Color.black.opacity(0.4)
                            ProgressView().tint(.white)
                        }
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .rotationEffect(.degrees(motion.uiAngle))
                }
                .buttonStyle(.plain)
                .disabled(model.recentAssetIDs.isEmpty && model.lastThumbnail == nil)
                .accessibilityLabel("相册")

                Spacer()
                currentStyleButton
            }

            ShutterButton(enabled: model.countdown > 0 || model.canShoot,
                          developing: model.processingCount > 0) {
                takePhoto()
            }
            .accessibilityLabel("拍照")
        }
    }

    private func takePhoto() {
        if model.countdown > 0 {
            model.cancelSelfTimer()     // 倒计时中再按一次 = 取消
            return
        }
        guard model.canShoot else { return }
        // 按快门不震动：Taptic 震动正好落在曝光期间（室内 1/15–1/30 秒），会把照片震糊。系统相机按快门也不震。
        model.shutterPressed()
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
