import SwiftUI

/// 风格调节面板：风格强度、颗粒、光晕、暗角、曝光、对比度、饱和度、色温、肤色/中性灰保护
struct StyleAdjustPanel: View {
    let style: FilmStyle
    let nativeFilm: Bool
    @Binding var adjustments: StyleAdjustments
    var onReset: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(style.title).font(.headline)
                    Text(style.category == .original ? "不加滤镜" : "\(style.name) · \(style.category.title)")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("重置") { onReset() }
                    .buttonStyle(.bordered)
            }
            .padding(.horizontal, 20)
            .padding(.top, 18)
            .padding(.bottom, 8)

            ScrollView {
                VStack(spacing: 14) {
                    if let note = style.note {
                        Text(note).font(.caption).foregroundStyle(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if style.usesLUT {
                        AdjustSlider(title: "风格强度", value: $adjustments.strength, range: 0...1, format: .percent)
                    }
                    if nativeFilm && style.native != nil {
                        AdjustSlider(title: "胶片质感", value: $adjustments.filmTexture, range: 0...1, format: .percent)
                        Text("随曝光改变影调、颗粒和边缘柔度。调到 0% 可对比原有效果。")
                            .font(.caption2).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    AdjustSlider(title: "颗粒", value: $adjustments.grain, range: 0...1, format: .percent)
                    AdjustSlider(title: "颗粒大小", value: $adjustments.grainSize, range: 0.5...2, format: .multiplier)
                    AdjustSlider(title: "柔光", value: $adjustments.bloom, range: 0...1, format: .percent)
                    AdjustSlider(title: "光晕", value: $adjustments.halation, range: 0...1, format: .percent)
                    AdjustSlider(title: "暗角", value: $adjustments.vignette, range: 0...1, format: .percent)
                    Divider().opacity(0.4)
                    AdjustSlider(title: "曝光", value: $adjustments.exposure, range: -2...2, format: .ev)
                    AdjustSlider(title: "对比度", value: $adjustments.contrast, range: -1...1, format: .signed)
                    AdjustSlider(title: "饱和度", value: $adjustments.saturation, range: -1...1, format: .signed)
                    AdjustSlider(title: "色温", value: $adjustments.temperature, range: -1...1, format: .temperature)
                    if style.allowsProtection {
                        Divider().opacity(0.4)
                        AdjustSlider(title: "肤色保护", value: $adjustments.skinProtect, range: 0...1, format: .percent)
                        AdjustSlider(title: "中性灰保护", value: $adjustments.neutralProtect, range: 0...1, format: .percent)
                        Text("LUT 让肤色或白色物体明显偏色时，调高保护会保留 LUT 的明暗变化，把颜色拉回原样。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 30)
            }
        }
    }
}

enum AdjustFormat {
    case percent, signed, ev, multiplier, temperature
}

struct AdjustSlider: View {
    let title: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let format: AdjustFormat

    private var label: String {
        switch format {
        case .percent: return "\(Int((value * 100).rounded()))%"
        case .signed: return String(format: "%+d", Int((value * 100).rounded()))
        case .ev: return String(format: "%+.1f EV", value)
        case .multiplier: return String(format: "%.2f×", value)
        case .temperature:
            let v = Int((value * 100).rounded())
            return v == 0 ? "0" : (v > 0 ? "暖 \(v)" : "冷 \(-v)")
        }
    }

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(label).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range)
                .tint(.yellow)
        }
    }
}
