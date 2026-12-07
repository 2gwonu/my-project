import SwiftUI
import UIKit

/// 横向滑动的风格列表：按 原片 / 负片 / 反转 / 黑白 / 导入 分组，每个风格带实时小预览。
struct StyleStripView: View {
    @ObservedObject var model: CameraViewModel
    var onTapSelected: () -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(model.styleGroups) { group in
                        GroupLabel(title: group.category.shortTitle)
                        ForEach(group.styles) { style in
                            StyleCell(style: style,
                                      thumbnail: model.styleThumbnails[style.id],
                                      selected: style.id == model.selectedStyleID)
                                .id(style.id)
                                .onTapGesture {
                                    if style.id == model.selectedStyleID {
                                        onTapSelected()
                                    } else {
                                        let generator = UISelectionFeedbackGenerator()
                                        generator.selectionChanged()
                                        model.select(styleID: style.id)
                                    }
                                }
                        }
                    }
                }
                .padding(.horizontal, 12)
            }
            .onChange(of: model.stylesLoaded) { _, loaded in
                if loaded { proxy.scrollTo(model.selectedStyleID, anchor: .center) }
            }
        }
        .frame(height: 92)
    }
}

private struct GroupLabel: View {
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.white.opacity(0.55))
            .fixedSize()
            .rotationEffect(.degrees(-90))
            .frame(width: 14, height: 68)
    }
}

struct StyleCell: View {
    let style: FilmStyle
    let thumbnail: CGImage?
    let selected: Bool

    var body: some View {
        VStack(spacing: 4) {
            ZStack {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Color.white.opacity(0.08)
                }
            }
            .frame(width: 52, height: 68)
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .overlay(
                RoundedRectangle(cornerRadius: 7)
                    .stroke(selected ? Color.yellow : Color.white.opacity(0.15), lineWidth: selected ? 2 : 0.5)
            )
            Text(style.name)
                .font(.system(size: 10, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? Color.yellow : Color.white.opacity(0.85))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: 60)
        }
        .contentShape(Rectangle())
    }
}
