import PhotosUI
import SwiftUI
import UIKit

/// 从底部滑出的“风格抽屉”：样张来源（取景定格 / 自选样张）+ 分类筛选 + 横向风格卡片 + 颗粒快捷调节。
/// - 取景：打开抽屉那一刻的取景画面定格下来，每张卡片是这个画面套上该风格（不实时刷新，可点 ↻ 重新定格）；
/// - 样张：从相册选一张照片（最好有人、天空、绿植、白色的东西），所有风格都在它上面对比；
///   上方大图是当前风格，按住看原片。
/// 点卡片切换风格；再点一次已选中的卡片，或点右上角“调节”，打开完整调节面板。
/// 往下拖顶部把手、点 ✕、或再点一次下方的风格按钮都能收起。
struct StyleDrawer: View {
    @ObservedObject var model: CameraViewModel
    @Binding var isOpen: Bool
    var onMore: () -> Void

    /// nil = 全部
    @State private var filter: StyleCategory?
    @State private var pickerItem: PhotosPickerItem?
    @State private var showOriginal = false
    @GestureState private var dragOffset: CGFloat = 0

    private var categories: [StyleCategory] {
        model.styleGroups.map(\.category).filter { $0 != .original }
    }

    private var visibleStyles: [FilmStyle] {
        let all = model.styleGroups.flatMap(\.styles)
        guard let filter else { return all }
        return all.filter { $0.category == filter || $0.category == .original }
    }

    var body: some View {
        VStack(spacing: 12) {
            header
            sampleSourceRow
            if model.sampleMode == .reference {
                referencePanel
            }
            if categories.count > 1 {
                categoryChips
            }
            cards
            grainRow
        }
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity)
        .background {
            UnevenRoundedRectangle(topLeadingRadius: 22, topTrailingRadius: 22)
                .fill(.ultraThinMaterial)
                .ignoresSafeArea(edges: .bottom)
        }
        .environment(\.colorScheme, .dark)
        .offset(y: max(dragOffset, 0))
    }

    // MARK: - 顶部：把手 + 标题

    private var header: some View {
        VStack(spacing: 8) {
            Capsule()
                .fill(Color.white.opacity(0.35))
                .frame(width: 38, height: 5)
                .padding(.top, 8)
            HStack(spacing: 12) {
                Text("胶片风格").font(.headline)
                Spacer()
                Button(action: onMore) {
                    Label("调节", systemImage: "slider.horizontal.3")
                        .font(.subheadline.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.12), in: Capsule())
                }
                Button {
                    isOpen = false
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .bold))
                        .frame(width: 30, height: 30)
                        .background(Color.white.opacity(0.12), in: Circle())
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 18)
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 8)
                .updating($dragOffset) { value, state, _ in
                    state = value.translation.height
                }
                .onEnded { value in
                    if value.translation.height > 70 { isOpen = false }
                }
        )
    }

    // MARK: - 样张来源

    private var sampleSourceRow: some View {
        HStack(spacing: 10) {
            Picker("样张", selection: $model.sampleMode) {
                Text("取景画面").tag(CameraViewModel.StyleSampleMode.viewfinder)
                Text("我的样张").tag(CameraViewModel.StyleSampleMode.reference)
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 220)
            Spacer()
            if model.sampleMode == .viewfinder {
                Button {
                    model.refreshStyleSamples(newSnapshot: true)
                } label: {
                    Label("重新定格", systemImage: "arrow.clockwise")
                        .font(.footnote.weight(.medium))
                }
            } else if model.hasReference {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("换一张", systemImage: "photo")
                        .font(.footnote.weight(.medium))
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .onChange(of: pickerItem) { _, item in
            guard let item else { return }
            Task {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    model.setReference(data: data)
                }
                pickerItem = nil
            }
        }
    }

    /// 样张大图：当前风格；按住看原片
    private var referencePanel: some View {
        Group {
            if model.hasReference {
                ZStack(alignment: .bottomLeading) {
                    Color.black.opacity(0.25)
                    if let img = showOriginal ? model.referenceOriginalLarge : model.referenceLarge {
                        Image(decorative: img, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    Text(showOriginal ? "原片" : "按住看原片")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.black.opacity(0.5), in: Capsule())
                        .foregroundStyle(showOriginal ? Color.yellow : Color.white)
                        .padding(8)
                }
                .frame(height: 230)
                .frame(maxWidth: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { _ in if !showOriginal { showOriginal = true } }
                        .onEnded { _ in showOriginal = false }
                )
            } else {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    VStack(spacing: 8) {
                        if model.loadingReference {
                            ProgressView().tint(.white)
                        } else {
                            Image(systemName: "photo.badge.plus").font(.system(size: 28, weight: .light))
                        }
                        Text("从相册选一张照片当样张").font(.subheadline.weight(.medium))
                        Text("最好同时有人、天空、绿植和白色的东西。\n所有风格都在这张照片上渲染，方便对比。")
                            .font(.caption)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.6))
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 150)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }
                .foregroundStyle(.white)
            }
        }
        .padding(.horizontal, 18)
    }

    // MARK: - 分类

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(title: "全部", selected: filter == nil) { filter = nil }
                ForEach(categories) { cat in
                    chip(title: cat.shortTitle, selected: filter == cat) { filter = cat }
                }
            }
            .padding(.horizontal, 18)
        }
    }

    private func chip(title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(selected ? .semibold : .regular))
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .background(selected ? Color.white : Color.white.opacity(0.1), in: Capsule())
                .foregroundStyle(selected ? Color.black : Color.white)
        }
    }

    // MARK: - 风格卡片

    private var cards: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 10) {
                    ForEach(visibleStyles) { style in
                        StyleCard(style: style,
                                  thumbnail: model.styleThumbnails[style.id],
                                  selected: style.id == model.selectedStyleID)
                            .id(style.id)
                            .onTapGesture {
                                if style.id == model.selectedStyleID {
                                    onMore()
                                } else {
                                    UISelectionFeedbackGenerator().selectionChanged()
                                    model.select(styleID: style.id)
                                }
                            }
                    }
                }
                .padding(.horizontal, 18)
            }
            .frame(height: 136)
            .onAppear { proxy.scrollTo(model.selectedStyleID, anchor: .center) }
            .onChange(of: filter) { _, _ in
                proxy.scrollTo(model.selectedStyleID, anchor: .center)
            }
        }
    }

    // MARK: - 颗粒快捷调节（完整参数在“调节”里）

    private var grainRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "circle.dotted")
                .font(.system(size: 15, weight: .medium))
            Text("颗粒").font(.subheadline)
            Slider(value: $model.adjustments.grain, in: 0...1)
                .tint(.yellow)
            Text(model.adjustments.grain < 0.005 ? "关" : "\(Int((model.adjustments.grain * 100).rounded()))%")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 42, alignment: .trailing)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
    }
}

/// 一张风格卡片：实时小预览 + 中文名 + 胶片型号
struct StyleCard: View {
    let style: FilmStyle
    let thumbnail: CGImage?
    let selected: Bool

    var body: some View {
        VStack(spacing: 5) {
            ZStack {
                if let thumbnail {
                    Image(decorative: thumbnail, scale: 1)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                } else {
                    Color.white.opacity(0.08)
                }
            }
            .frame(width: 66, height: 88)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected ? Color.yellow : Color.white.opacity(0.15), lineWidth: selected ? 2.5 : 0.5)
            )
            VStack(spacing: 1) {
                Text(style.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .medium))
                    .foregroundStyle(selected ? Color.yellow : Color.white)
                Text(style.subtitle)
                    .font(.system(size: 9.5))
                    .foregroundStyle(Color.white.opacity(0.55))
            }
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            .frame(width: 74)
        }
        .contentShape(Rectangle())
    }
}
