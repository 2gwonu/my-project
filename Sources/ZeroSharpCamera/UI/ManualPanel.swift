import SwiftUI
import UIKit

/// 手动对焦 / ISO / 快门面板（点取景框下方的 ISO·快门读数打开）。
/// · 对焦：AF / MF；拖动滑杆直接进入手动对焦，画面上清晰的边缘描红（峰值对焦，只显示、不进照片）
/// · ISO、快门各自可以“自动 / 手动”：只手动一项 = 快门优先 / ISO 优先，另一项按相机测光自动跟随；两项都手动 = 全手动
struct ManualPanel: View {
    @ObservedObject var model: CameraViewModel
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            focusRow
            stopRow(label: "ISO",
                    auto: model.manualISO == nil,
                    stops: model.isoStops.map(Double.init),
                    current: Double(model.manualISO ?? model.liveISO),
                    text: { "\(Int($0.rounded()))" },
                    log: true) { v in model.setManualISO(v.map { Float($0) }) }
            stopRow(label: "快门",
                    auto: model.manualShutter == nil,
                    stops: model.shutterStops,
                    current: model.manualShutter ?? model.liveShutter,
                    text: CameraViewModel.shutterText,
                    log: true) { v in model.setManualShutter(v) }
            HStack(spacing: 8) {
                Text(footer)
                    .font(.system(size: 11))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if model.manualExposureActive {
                    Text(String(format: "测光 %+.1f", model.meterOffset))
                        .font(.system(size: 12, weight: .semibold).monospacedDigit())
                        .foregroundStyle(abs(model.meterOffset) > 1 ? Color.orange : Color.white)
                }
                if model.manualExposureActive || model.manualFocusOn {
                    Button {
                        UISelectionFeedbackGenerator().selectionChanged()
                        model.resetManual()
                    } label: {
                        Text("全部自动")
                            .font(.system(size: 12, weight: .semibold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(Color.white.opacity(0.15), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .panelBackground()
    }

    private var footer: String {
        switch (model.manualISO != nil, model.manualShutter != nil) {
        case (true, true): return "全手动：亮度只由 ISO 和快门决定，成片不再自动调亮度。“测光”是相机认为偏亮(+)或偏暗(−)多少档。"
        case (false, true): return "快门优先：ISO 按测光自动跟随，曝光补偿照常有效。"
        case (true, false): return "ISO 优先：快门按测光自动跟随（最慢 1/15 秒），曝光补偿照常有效。"
        default:
            return model.manualFocusOn ? "手动对焦：红色描边 = 合焦的地方。点画面不再对焦。" : "拖动滑杆即切到手动；点 A 在自动 / 手动之间切换。"
        }
    }

    private var focusRow: some View {
        HStack(spacing: 10) {
            modeButton(model.manualFocusOn ? "MF" : "AF", manual: model.manualFocusOn) {
                model.setManualFocusEnabled(!model.manualFocusOn)
            }
            Image(systemName: "camera.macro").font(.system(size: 12))
            Slider(value: Binding(get: { Double(model.focusPosition) },
                                  set: { model.setFocusPosition(Float($0)) }),
                   in: 0...1)
                .tint(.yellow)
                .disabled(!(model.manualCaps?.manualFocus ?? true))
            Image(systemName: "mountain.2").font(.system(size: 12))
            Button {
                UISelectionFeedbackGenerator().selectionChanged()
                settings.focusPeaking.toggle()
            } label: {
                Image(systemName: settings.focusPeaking ? "scope" : "circle.dashed")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(settings.focusPeaking ? Color.red : Color.white.opacity(0.5))
                    .frame(width: 30, height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(settings.focusPeaking ? "关闭峰值对焦" : "打开峰值对焦")
        }
    }

    private func modeButton(_ title: String, manual: Bool, action: @escaping () -> Void) -> some View {
        Button {
            UISelectionFeedbackGenerator().selectionChanged()
            action()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .heavy))
                .foregroundStyle(manual ? Color.black : Color.white)
                .frame(width: 42, height: 24)
                .background(manual ? Color.yellow : Color.white.opacity(0.15), in: Capsule())
        }
        .buttonStyle(.plain)
    }

    /// 一行档位滑杆。auto 时滑杆停在当前实际值上，拖动就切到手动
    private func stopRow(label: String, auto: Bool, stops: [Double], current: Double,
                         text: @escaping (Double) -> String, log: Bool,
                         set: @escaping (Double?) -> Void) -> some View {
        let index = Self.nearest(stops, current, log: log)
        return HStack(spacing: 10) {
            modeButton(auto ? "\(label) A" : label, manual: !auto) {
                if auto, !stops.isEmpty { set(stops[index]) } else { set(nil) }
            }
            if stops.count > 1 {
                Slider(value: Binding(get: { Double(index) },
                                      set: { set(stops[min(max(Int($0.rounded()), 0), stops.count - 1)]) }),
                       in: 0...Double(stops.count - 1), step: 1)
                    .tint(.yellow)
            } else {
                Spacer()
            }
            Text(auto ? "自动" : text(current))
                .font(.system(size: 12, weight: .semibold).monospacedDigit())
                .foregroundStyle(auto ? Color.white.opacity(0.6) : Color.yellow)
                .frame(width: 52, alignment: .trailing)
        }
    }

    private static func nearest(_ stops: [Double], _ v: Double, log: Bool) -> Int {
        guard !stops.isEmpty, v > 0 else { return 0 }
        var best = 0
        var bestD = Double.infinity
        for (i, s) in stops.enumerated() {
            let d = log ? abs(Foundation.log(s / v)) : abs(s - v)
            if d < bestD { bestD = d; best = i }
        }
        return best
    }
}

/// 画幅遮罩：4:3 取景框里，成片裁掉的部分压暗（只显示）
struct AspectMask: View {
    let aspect: FrameAspect

    var body: some View {
        GeometryReader { geo in
            let full = CGRect(origin: .zero, size: geo.size)
            let r = aspect.rect(in: geo.size)
            if r.size != geo.size {
                Path { p in
                    p.addRect(full)
                    p.addRect(r)
                }
                .fill(Color.black.opacity(0.72), style: FillStyle(eoFill: true))
                Rectangle()
                    .stroke(Color.white.opacity(0.35), lineWidth: 0.5)
                    .frame(width: r.width, height: r.height)
                    .position(x: r.midX, y: r.midY)
            }
        }
        .allowsHitTesting(false)
    }
}

/// 定时自拍倒计时的大数字
struct CountdownOverlay: View {
    let seconds: Int

    var body: some View {
        Text("\(seconds)")
            .font(.system(size: 96, weight: .thin).monospacedDigit())
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 8)
            .contentTransition(.numericText(countsDown: true))
            .animation(.easeOut(duration: 0.25), value: seconds)
            .allowsHitTesting(false)
    }
}
