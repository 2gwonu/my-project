import SwiftUI
import UIKit

/// 查看刚拍的照片；有 DNG 原片的照片可以重新选择风格，导出新的 JPEG/HEIC（不影响原图）。
struct PhotoViewerView: View {
    @ObservedObject var model: CameraViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String = ""
    @State private var showRedevelop = false

    var body: some View {
        NavigationStack {
            Group {
                if model.recentAssetIDs.isEmpty || !PhotoLibraryService.canRead {
                    fallback
                } else {
                    TabView(selection: $selection) {
                        ForEach(model.recentAssetIDs, id: \.self) { id in
                            AssetPage(localID: id).tag(id)
                        }
                    }
                    .tabViewStyle(.page(indexDisplayMode: .never))
                }
            }
            .background(Color.black.ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .principal) {
                    if let r = model.record(for: selection) {
                        VStack(spacing: 0) {
                            Text(r.styleName).font(.subheadline.bold())
                            Text(r.date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if model.record(for: selection)?.hasDNG == true {
                        Button("重新冲洗") { showRedevelop = true }
                    }
                }
            }
            .toolbarBackground(.visible, for: .navigationBar)
        }
        .onAppear {
            if selection.isEmpty { selection = model.recentAssetIDs.first ?? "" }
        }
        .sheet(isPresented: $showRedevelop) {
            RedevelopView(model: model, assetID: selection)
                .preferredColorScheme(.dark)
        }
    }

    private var fallback: some View {
        VStack(spacing: 16) {
            if let thumb = model.lastThumbnail {
                Image(uiImage: thumb).resizable().aspectRatio(contentMode: .fit)
            }
            if !PhotoLibraryService.canRead {
                Text("没有相册读取权限，只能显示最后一张的缩略图。请在系统设置中允许零锐化相机访问照片。")
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct AssetPage: View {
    let localID: String
    @State private var image: UIImage?
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1
    @State private var missing = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .scaleEffect(scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { v in scale = min(max(lastScale * v.magnification, 1), 6) }
                            .onEnded { _ in lastScale = scale }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.easeOut(duration: 0.2)) {
                            scale = scale > 1 ? 1 : 3
                            lastScale = scale
                        }
                    }
            } else if missing {
                Text("照片已被删除或无法读取").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: localID) {
            let size = CGSize(width: 2400, height: 2400)
            let id = localID
            let loaded: UIImage? = await withCheckedContinuation { cont in
                PhotoLibraryService.loadImage(id: id, targetSize: size) { img in
                    cont.resume(returning: img)
                }
            }
            image = loaded
            missing = loaded == nil
        }
    }
}

/// 重新冲洗：从 DNG 原片按新风格导出一张新的照片
struct RedevelopView: View {
    @ObservedObject var model: CameraViewModel
    let assetID: String
    @Environment(\.dismiss) private var dismiss

    @State private var dng: Data?
    @State private var loadError: String?
    @State private var styleID: String = FilmStyle.originalID
    @State private var adjustments = FilmStyleDefaults.original
    @State private var previewImage: CGImage?
    @State private var rendering = false
    @State private var pendingRender = false
    @State private var exporting = false

    private var style: FilmStyle { model.styles.first { $0.id == styleID } ?? .original }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ZStack {
                    Color.black
                    if let previewImage {
                        Image(decorative: previewImage, scale: 1)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    }
                    if let loadError {
                        Text(loadError).foregroundStyle(.secondary).padding()
                    } else if dng == nil || rendering {
                        ProgressView().tint(.white)
                    }
                }
                .frame(height: 300)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(model.styles) { s in
                            Text(s.title)
                                .font(.footnote)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .background(s.id == styleID ? Color.yellow : Color.white.opacity(0.1), in: Capsule())
                                .foregroundStyle(s.id == styleID ? Color.black : Color.white)
                                .onTapGesture { choose(s) }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }

                StyleAdjustPanel(style: style, adjustments: $adjustments) {
                    adjustments = style.defaults
                }
            }
            .navigationTitle("重新冲洗")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(exporting ? "导出中…" : "导出新照片") { export() }
                        .disabled(dng == nil || exporting)
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: adjustments) { _, _ in renderPreview() }
    }

    private func load() {
        styleID = model.selectedStyleID
        adjustments = model.adjustments
        // DNG 可能和照片合并保存（附加资源），也可能单独存成了另一张照片
        let dngID = model.record(for: assetID)?.dngAssetID ?? assetID
        PhotoLibraryService.loadDNG(id: dngID) { result in
            Task { @MainActor in
                switch result {
                case .success(let data):
                    dng = data
                    renderPreview()
                case .failure(let error):
                    loadError = error.localizedDescription
                }
            }
        }
    }

    private func choose(_ s: FilmStyle) {
        styleID = s.id
        adjustments = s.defaults
        renderPreview()
    }

    private func renderPreview() {
        guard let dng else { return }
        if rendering {
            pendingRender = true
            return
        }
        rendering = true
        model.previewRedevelop(dng: dng, record: model.record(for: assetID), style: style,
                               adjustments: adjustments) { image in
            if let image { previewImage = image }
            rendering = false
            if pendingRender {
                pendingRender = false
                renderPreview()
            }
        }
    }

    private func export() {
        guard let dng else { return }
        exporting = true
        model.exportRedevelop(dng: dng, record: model.record(for: assetID), style: style,
                              adjustments: adjustments) { ok in
            exporting = false
            if ok { dismiss() }
        }
    }
}
