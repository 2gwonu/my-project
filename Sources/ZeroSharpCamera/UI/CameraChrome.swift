import CoreMotion
import SwiftUI
import UIKit

// MARK: - 实时曝光读数

/// 取景框下方的 ISO / 快门 / 光圈读数。单独一个对象，每秒刷新几次时只重绘读数这一小块。
@MainActor
final class LiveReadout: ObservableObject {
    @Published private(set) var iso = ""
    @Published private(set) var shutter = ""
    @Published private(set) var aperture = ""

    func update(iso: Float, time: Float, aperture f: Float) {
        let i = "ISO \(Int(iso.rounded()))"
        let s: String
        if time >= 0.5 {
            s = String(format: "%.1f″", time)
        } else {
            s = "1/\(Int((1 / max(time, 1e-5)).rounded()))"
        }
        let a = f > 0 ? String(format: "ƒ%.1f", f) : ""
        if i != self.iso { self.iso = i }
        if s != self.shutter { self.shutter = s }
        if a != self.aperture { self.aperture = a }
    }
}

struct ReadoutBar: View {
    @ObservedObject var readout: LiveReadout
    let spotMetering: Bool
    let highlightBias: Float
    /// 高光保护在宽容度预留之外又压暗了（橙色）；只是胶片宽容度预留时用普通颜色
    let guardActive: Bool
    /// 有手动对焦 / 手动曝光（读数显示黄色，前面带 M）
    var manual = false
    /// 手动面板开着
    var manualOpen = false
    /// 点“点测光”标签：取消点测光，回到整体测光
    var onCancelSpot: () -> Void = {}
    /// 点 ISO / 快门读数：打开手动面板
    var onTap: () -> Void = {}

    var body: some View {
        HStack(spacing: 14) {
            Button(action: onTap) {
                HStack(spacing: 14) {
                    Image(systemName: manual ? "m.circle.fill" : "slider.horizontal.3")
                        .font(.system(size: 12, weight: .semibold))
                    item(readout.iso)
                    item(readout.shutter)
                    if !readout.aperture.isEmpty { item(readout.aperture) }
                }
                .foregroundStyle(manualOpen || manual ? Color.yellow : Color.white.opacity(0.62))
                .padding(.vertical, 8)          // 点击区域大一点
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("手动对焦、ISO、快门")
            if spotMetering {
                Button(action: onCancelSpot) {
                    HStack(spacing: 4) {
                        Image(systemName: "scope")
                        Text("点测光")
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 11))
                            .opacity(0.8)
                    }
                    .foregroundStyle(Color.yellow)
                    .padding(.vertical, 6)       // 点击区域大一点
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消点测光")
            } else if highlightBias < -0.05 {
                // 只有胶片宽容度预留时写“胶片余量”；亮处保护又额外压暗时写“保亮处”（橙色）
                Label(String(format: guardActive ? "保亮处 %.1f" : "胶片余量 %.1f", highlightBias), systemImage: "sun.max")
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(guardActive ? Color.orange : Color.white.opacity(0.62))
            }
        }
        .font(.system(size: 11, weight: .semibold, design: .monospaced))
        .foregroundStyle(Color.white.opacity(0.62))
        .lineLimit(1)
        .frame(height: 18)
        .animation(.easeOut(duration: 0.2), value: spotMetering)
        .accessibilityElement(children: .contain)
    }

    private func item(_ s: String) -> some View {
        Text(s.isEmpty ? "—" : s)
    }
}

// MARK: - 手抖测量（拍照前“稳了再拍”）

/// 最近一次陀螺仪读数：手机转动的角速度（弧度/秒，系统已扣除零漂）。
/// 拍照时按它判断“现在曝光会不会糊”，见 CameraViewModel.waitUntilSteady。
@MainActor
enum ShakeMeter {
    private(set) static var rate: Double = 0
    private(set) static var stamp: CFTimeInterval = 0
    /// 拍照前后这段时间里不发任何震动（Taptic 震动本身会把正在曝光的照片震糊）
    static var quietUntil: CFTimeInterval = 0
    static var quiet: Bool { CACurrentMediaTime() < quietUntil }

    static func record(_ r: CMRotationRate) {
        rate = (r.x * r.x + r.y * r.y + r.z * r.z).squareRoot()
        stamp = CACurrentMediaTime()
    }

    /// 读数是否新鲜（陀螺仪停了、或者风格抽屉打开时不更新）
    static var fresh: Bool { CACurrentMediaTime() - stamp < 0.1 }
}

// MARK: - 手机姿态：图标随手机旋转 + 水平仪

/// 界面固定竖屏；手机横过来时，图标和文字转过来保持正向（专业相机的做法）。
/// 角度只在“换方向”时发布，平时不触发整页重绘；水平仪的连续角度放在单独的 LevelModel 里。
@MainActor
final class MotionMonitor: ObservableObject {
    /// 图标应该旋转的角度（度）：0 竖拿，90 / -90 横拿
    @Published private(set) var uiAngle: Double = 0
    let level = LevelModel()

    private let manager = CMMotionManager()
    private var snapped: Double = 0

    func start() {
        guard manager.isDeviceMotionAvailable, !manager.isDeviceMotionActive else { return }
        // 60 次/秒：拍照前判断手抖要跟得上（按快门的那一下只持续约 0.1 秒）
        manager.deviceMotionUpdateInterval = 1.0 / 60.0
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            let g = motion.gravity
            // 回调在主队列上
            MainActor.assumeIsolated {
                ShakeMeter.record(motion.rotationRate)
                self?.handle(gx: g.x, gy: g.y, gz: g.z)
            }
        }
    }

    func stop() {
        manager.stopDeviceMotionUpdates()
    }

    private func handle(gx: Double, gy: Double, gz: Double) {
        // θ：手机绕屏幕法线转了多少度（竖拿 0，逆时针横过来 -90，顺时针 +90）
        let theta = atan2(gx, -gy) * 180 / .pi
        let flat = abs(gz) > 0.85          // 平放（拍桌面、拍天）：方向不可靠，保持不变
        if !flat {
            // 带滞回地吸附到 0 / ±90（倒拿不转）
            for candidate in [0.0, 90.0, -90.0] where abs(theta - candidate) < 35 && candidate != snapped {
                snapped = candidate
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { uiAngle = -candidate }
            }
        }
        level.update(theta: theta, snapped: snapped, flat: flat)
    }
}

@MainActor
final class LevelModel: ObservableObject {
    /// 地平线在屏幕上的角度（度）
    @Published private(set) var horizonAngle: Double = 0
    /// 相对当前拿法还歪了多少度
    @Published private(set) var residual: Double = 0
    @Published private(set) var visible = false
    @Published private(set) var isLevel = false
    /// 当前拿法（0 / ±90），用于画参考刻度
    @Published private(set) var snapped: Double = 0

    private let haptic = UIImpactFeedbackGenerator(style: .light)

    func update(theta: Double, snapped s: Double, flat: Bool) {
        let r = theta - s
        let show = !flat && abs(r) < 12
        let level = show && abs(r) < 0.8
        if level && !isLevel && !ShakeMeter.quiet { haptic.impactOccurred() }
        horizonAngle = -theta
        residual = r
        snapped = s
        if show != visible { visible = show }
        if level != isLevel { isLevel = level }
    }
}

/// 水平仪：中间一条线代表真实地平线，两侧短刻度代表手机当前的“水平”。对齐时变黄并轻震一下。
struct LevelIndicator: View {
    @ObservedObject var level: LevelModel

    var body: some View {
        let color = level.isLevel ? Color.yellow : Color.white
        ZStack {
            // 手机的“水平”参考：两段短刻度
            HStack(spacing: 120) {
                Capsule().frame(width: 22, height: 1.5)
                Capsule().frame(width: 22, height: 1.5)
            }
            .foregroundStyle(color.opacity(0.9))
            .rotationEffect(.degrees(-level.snapped))
            // 真实地平线
            Capsule()
                .fill(color)
                .frame(width: 110, height: 1.5)
                .rotationEffect(.degrees(level.horizonAngle))
        }
        .shadow(color: .black.opacity(0.5), radius: 1.5)
        .opacity(level.visible ? 1 : 0)
        .animation(.easeOut(duration: 0.2), value: level.visible)
        .animation(.easeOut(duration: 0.15), value: level.isLevel)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - 快门

/// 快门：按下缩小；有照片在冲洗时外圈出现转动的进度弧
struct ShutterButton: View {
    let enabled: Bool
    let developing: Bool
    let action: () -> Void
    @State private var pressed = false
    @State private var spin = false

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle().stroke(Color.white.opacity(developing ? 0.35 : 1), lineWidth: 4)
                    .frame(width: 78, height: 78)
                if developing {
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(Color.white, style: StrokeStyle(lineWidth: 4, lineCap: .round))
                        .frame(width: 78, height: 78)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                        .animation(.linear(duration: 0.9).repeatForever(autoreverses: false), value: spin)
                        .onAppear { spin = true }
                        .onDisappear { spin = false }
                }
                Circle().fill(.white).frame(width: 64, height: 64)
                    .scaleEffect(pressed ? 0.86 : 1)
                    .animation(.spring(response: 0.18, dampingFraction: 0.6), value: pressed)
            }
            .frame(width: 84, height: 84)
            .contentShape(Circle())
        }
        .buttonStyle(PressStyle(pressed: $pressed))
        .opacity(enabled ? 1 : 0.4)
        .disabled(!enabled)
    }
}

struct PressStyle: ButtonStyle {
    @Binding var pressed: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .onChange(of: configuration.isPressed) { _, newValue in
                pressed = newValue
            }
    }
}

// MARK: - 对焦 / 测光框

/// 点按后的对焦框：缩放出现；点测光期间一直留在那里（半透明，带一个小太阳），回到整体测光后淡出
struct FocusIndicator: View {
    let token: Int
    let locked: Bool
    @State private var visible = true
    @State private var scale: CGFloat = 1.4
    @State private var dim = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            RoundedRectangle(cornerRadius: 4)
                .stroke(Color.yellow, lineWidth: 1.5)
                .frame(width: 72, height: 72)
            Image(systemName: "sun.max.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.yellow)
                .offset(x: 16, y: -2)
                .opacity(locked ? 1 : 0)
        }
        .scaleEffect(scale)
        .opacity(visible ? (dim ? 0.55 : 1) : 0)
        .shadow(color: .black.opacity(0.4), radius: 1)
        .onAppear { animate() }
        .onChange(of: token) { _, _ in animate() }
        .onChange(of: locked) { _, now in
            if now {
                // 点测光是在点按之后才生效的：生效后留在原地（半透明）
                withAnimation(.easeInOut(duration: 0.4).delay(1.0)) {
                    visible = true
                    dim = true
                }
            } else {
                withAnimation(.easeIn(duration: 0.3)) { visible = false }
            }
        }
    }

    private func animate() {
        visible = true
        dim = false
        scale = 1.4
        UIImpactFeedbackGenerator(style: .light).impactOccurred(intensity: 0.6)
        withAnimation(.spring(response: 0.25, dampingFraction: 0.7)) { scale = 1 }
        withAnimation(.easeInOut(duration: 0.4).delay(1.2)) {
            if locked { dim = true } else { visible = false }
        }
    }
}
