import AVKit
import SwiftUI
import UIKit

/// 取景框底部的白平衡面板：自动 / 锁定 / 预设 / 手动
struct WhiteBalancePanel: View {
    @ObservedObject var model: CameraViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    option(.auto, title: "自动", icon: "a.circle")
                    option(.locked, title: "锁定", icon: "lock.fill")
                    ForEach(WBPreset.allCases) { p in
                        option(.preset(p), title: p.title, icon: p.icon)
                    }
                    option(.manual, title: "手动", icon: "slider.horizontal.3")
                }
                .padding(.horizontal, 10)
            }
            detail
                .padding(.horizontal, 14)
        }
        .padding(.vertical, 10)
        .panelBackground()
    }

    private func option(_ choice: WBChoice, title: String, icon: String) -> some View {
        let selected = model.wbChoice == choice
        return Button {
            UISelectionFeedbackGenerator().selectionChanged()
            model.setWhiteBalance(choice)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold))
                Text(title).font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(selected ? Color.black : Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(selected ? Color.yellow : Color.white.opacity(0.12), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var detail: some View {
        switch model.wbChoice {
        case .auto:
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 10) {
                    Text("去偏色").font(.system(size: 12, weight: .medium))
                    Slider(value: $settings.wbStrength, in: 0...1, step: 0.05)
                        .tint(.yellow)
                    Text("\(Int((settings.wbStrength * 100).rounded()))%")
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .frame(width: 38, alignment: .trailing)
                }
                caption(model.measuredKelvin > 0
                        ? "现场光约 \(CameraViewModel.kelvinText(model.measuredKelvin))。App 去掉其中一部分偏色，保留一点氛围；拉到 100% 最中性。"
                        : "App 去掉一部分偏色，保留一点氛围；拉到 100% 最中性。")
            }
        case .locked:
            caption("白平衡已锁定（约 \(CameraViewModel.kelvinText(model.measuredKelvin))），换镜头、换场景都不变。点「自动」解锁。")
        case .preset(let p):
            caption("固定 \(Int(p.kelvin))K，不再自动校正。适合同一种光线下连续拍，颜色每张都一样。")
        case .manual:
            VStack(alignment: .leading, spacing: 6) {
                gradientSlider(title: "色温", value: $model.manualKelvin, range: 2500...8000, step: 50,
                               colors: [Color(red: 0.35, green: 0.55, blue: 1), .white, Color(red: 1, green: 0.7, blue: 0.3)],
                               text: CameraViewModel.kelvinText(model.manualKelvin))
                gradientSlider(title: "色调", value: $model.manualTint, range: -40...40, step: 1,
                               colors: [Color(red: 0.4, green: 0.9, blue: 0.4), .white, Color(red: 0.95, green: 0.45, blue: 0.9)],
                               text: model.manualTint == 0 ? "0" : String(format: "%+.0f", model.manualTint))
                caption("数值越小画面越冷（蓝），越大越暖（黄）。色调往左偏绿，往右偏品红。")
            }
        }
    }

    private func gradientSlider(title: String, value: Binding<Float>, range: ClosedRange<Float>, step: Float,
                                colors: [Color], text: String) -> some View {
        HStack(spacing: 10) {
            Text(title).font(.system(size: 12, weight: .medium))
            VStack(spacing: 1) {
                Slider(value: value, in: range, step: step)
                    .tint(Color.white.opacity(0.85))
                // 滑杆下方的色条：一眼看出往哪边是冷/暖、绿/品红
                Capsule()
                    .fill(LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing))
                    .frame(height: 3)
                    .padding(.horizontal, 2)
                    .opacity(0.9)
            }
            Text(text)
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .frame(width: 50, alignment: .trailing)
        }
    }

    private func caption(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(Color.white.opacity(0.7))
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 取景框底部的曝光补偿面板
struct ExposurePanel: View {
    @ObservedObject var model: CameraViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "sun.max").font(.system(size: 13))
                Slider(value: $model.exposureBias, in: model.biasRange, step: 0.1)
                    .tint(.yellow)
                Text(String(format: "%+.1f", model.exposureBias))
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .frame(width: 34, alignment: .trailing)
                Button {
                    UISelectionFeedbackGenerator().selectionChanged()
                    model.exposureBias = 0
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(model.exposureBias == 0 ? Color.white.opacity(0.35) : Color.yellow)
                }
                .disabled(model.exposureBias == 0)
            }
            Text(model.manualISO != nil && model.manualShutter != nil
                 ? "全手动曝光：亮度只由 ISO 和快门决定，曝光补偿不起作用。"
                 : model.manualExposureActive
                 ? "快门优先 / ISO 优先：补偿改变自动跟随的那一项，拍到的 RAW 就是这个亮度。"
                 : model.spotMetering
                 ? "按点按的位置测光：那一点亮度正常。移动手机、画面明显变化后自动回到整体测光。"
                 : model.highlightBias < -0.05
                 ? (model.highlightGuardActive
                    ? String(format: "亮处保护：拍摄时少曝光 %.1f 档（其中胶片宽容度预留 %.1f 档）。", -model.highlightBias,
                             min(model.filmHeadroom, -model.highlightBias))
                    : String(format: "胶片余量：负片风格拍摄时少曝光 %.1f 档，给高光多留层次，成片亮度会补回来（和亮处保护无关）。",
                             -model.highlightBias))
                 : "也可以直接在画面上下滑动调整。点按画面 = 对焦（测光不变）；长按 = 对焦并以那一点测光。")
                .font(.system(size: 11))
                .foregroundStyle(model.highlightGuardActive && !model.spotMetering ? Color.orange : Color.white.opacity(0.6))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .panelBackground()
    }
}

extension View {
    func panelBackground() -> some View {
        self
            .foregroundStyle(.white)
            .background(Color.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .padding(.horizontal, 10)
    }
}

/// 三分法网格线
struct GridOverlay: View {
    var body: some View {
        GeometryReader { geo in
            Path { p in
                let w = geo.size.width, h = geo.size.height
                for i in 1...2 {
                    let x = w * CGFloat(i) / 3
                    let y = h * CGFloat(i) / 3
                    p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: h))
                    p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: w, y: y))
                }
            }
            .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
    }
}

/// 音量键 / 相机控制键拍照：苹果的 AVCaptureEventInteraction（iOS 17.2+）。
/// 只在相机会话运行、App 在前台时生效；按下期间系统不会再调音量。更低的系统版本上什么也不做。
struct HardwareShutter: UIViewRepresentable {
    let action: () -> Void

    final class Coordinator {
        var action: () -> Void
        init(action: @escaping () -> Void) { self.action = action }
    }

    func makeCoordinator() -> Coordinator { Coordinator(action: action) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = true
        if #available(iOS 17.2, *) {
            let coordinator = context.coordinator
            let interaction = AVCaptureEventInteraction { event in
                if event.phase == .ended {
                    coordinator.action()
                }
            }
            view.addInteraction(interaction)
        }
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.action = action
    }
}
