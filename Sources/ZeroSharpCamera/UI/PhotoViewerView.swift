import SwiftUI
import UIKit

/// 查看刚拍的照片；有 DNG 原片的照片可以重新选择风格，导出新的 JPEG/HEIC（不影响原图）。
struct PhotoViewerView: View {
    @ObservedObject var model: CameraViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var selection: String = ""
    @State private var showRedevelop = false
    @State private var exportFiles: ExportFiles?
    @State private var exportingFiles = false
    @State private var exportError: String?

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
                        Menu {
                            Button("重新冲洗") { showRedevelop = true }
                            Button("导出成片和 DNG 原文件") { exportOriginals() }
                                .disabled(exportingFiles)
                        } label: {
                            if exportingFiles { ProgressView() } else { Image(systemName: "ellipsis.circle") }
                        }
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
        .sheet(item: $exportFiles) { files in
            ShareSheet(files: files)
        }
        .alert("导出失败", isPresented: Binding(get: { exportError != nil }, set: { if !$0 { exportError = nil } })) {
            Button("好", role: .cancel) {}
        } message: {
            Text(exportError ?? "")
        }
    }

    /// 对比拍摄用：把这张照片的成片和 DNG 原片原样（不重新编码）存成 app.jpg / app.dng，
    /// 用“存储到文件”放进场景文件夹，再从“文件”上传到 GitHub（见 docs/shooting-list.md）。
    private func exportOriginals() {
        guard !exportingFiles else { return }
        let id = selection
        let dngID = model.record(for: id)?.dngAssetID ?? id
        exportingFiles = true
        Task { @MainActor in
            defer { exportingFiles = false }
            let files = ExportFiles()
            do {
                files.urls = try await PhotoLibraryService.exportOriginals(
                    id: id, dngID: dngID, directory: files.directory)
                exportFiles = files
            } catch {
                exportError = error.localizedDescription
            }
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
    @State private var missing = false

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image)
            } else if missing {
                Text("照片已被删除或无法读取").foregroundStyle(.secondary)
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: localID) {
            // 长边 4096：1200 万像素的照片放大时能看到原始像素；4800 万的照片也不会占用过多内存
            let size = CGSize(width: 4096, height: 4096)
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

/// 可缩放、可拖动的照片（和系统“照片”App 一样用 UIScrollView 实现）：
/// · 双指缩放；放大后单指任意方向拖动，带回弹；
/// · 双击放大到点击的位置，再双击还原；
/// · 没放大、或拖到边缘时，继续左右滑动切换上一张 / 下一张。
private struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomScrollView {
        ZoomScrollView()
    }

    func updateUIView(_ view: ZoomScrollView, context: Context) {
        view.setImage(image)
    }
}

final class ZoomScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var lastBoundsSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        bouncesZoom = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        imageView.contentMode = .scaleToFill
        imageView.isUserInteractionEnabled = true
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setImage(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        lastBoundsSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != lastBoundsSize, bounds.width > 0, bounds.height > 0,
              let size = imageView.image?.size, size.width > 0, size.height > 0 else {
            centerImage()
            return
        }
        lastBoundsSize = bounds.size
        // 1 倍 = 整张照片刚好放进屏幕
        zoomScale = 1
        let fit = min(bounds.width / size.width, bounds.height / size.height)
        let fitted = CGSize(width: size.width * fit, height: size.height * fit)
        imageView.frame = CGRect(origin: .zero, size: fitted)
        contentSize = fitted
        minimumZoomScale = 1
        // 最大放大到“1 个照片像素 = 3 个屏幕像素”，至少 4 倍
        let screenScale = max(traitCollection.displayScale, 1)
        let pixelWidth = size.width * (imageView.image?.scale ?? 1)
        let pixelScale = pixelWidth / max(fitted.width * screenScale, 1)
        maximumZoomScale = max(4, pixelScale * 3)
        centerImage()
    }

    /// 图片比屏幕小的方向居中（缩放时也保持居中）
    private func centerImage() {
        let w = imageView.frame.width, h = imageView.frame.height
        let insetX = max(0, (bounds.width - w) / 2)
        let insetY = max(0, (bounds.height - h) / 2)
        contentInset = UIEdgeInsets(top: insetY, left: insetX, bottom: insetY, right: insetX)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            // 放大到点击的位置
            let target = min(maximumZoomScale, 3)
            let p = g.location(in: imageView)
            let w = bounds.width / target, h = bounds.height / target
            zoom(to: CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h), animated: true)
        }
    }
}

/// 重新冲洗：从 DNG 原片按新风格导出一张新的照片
struct RedevelopView: View {
    @ObservedObject var model: CameraViewModel
    let assetID: String
    @Environment(\.dismiss) private var dismiss

    @State private var source: RAWDeveloper.PreviewSource?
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
                    } else if source == nil || rendering {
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

                StyleAdjustPanel(style: style, nativeFilm: model.settings.nativeFilm, adjustments: $adjustments) {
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
                        .disabled(source == nil || exporting)
                }
            }
        }
        .onAppear(perform: load)
        .onChange(of: PreviewChoice(style: styleID, adjustments: adjustments)) { _, _ in renderPreview() }
    }

    private struct PreviewChoice: Equatable {
        let style: String
        let adjustments: StyleAdjustments
    }

    private func load() {
        guard source == nil else { return }
        styleID = model.selectedStyleID
        adjustments = model.adjustments
        // DNG 可能和照片合并保存（附加资源），也可能单独存成了另一张照片
        let dngID = model.record(for: assetID)?.dngAssetID ?? assetID
        PhotoLibraryService.loadDNG(id: dngID) { result in
            Task { @MainActor in
                switch result {
                case .success(let data):
                    source = RAWDeveloper.PreviewSource(dng: data)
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
    }

    private func renderPreview() {
        guard let source else { return }
        if rendering {
            pendingRender = true
            return
        }
        rendering = true
        model.previewRedevelop(source: source, record: model.record(for: assetID), style: style,
                               adjustments: adjustments) { image in
            rendering = false
            if pendingRender {
                pendingRender = false
                renderPreview()
            } else {
                previewImage = image
                loadError = image == nil ? "预览冲洗失败，请重试或换一个风格" : nil
            }
        }
    }

    private func export() {
        guard let source else { return }
        exporting = true
        model.exportRedevelop(dng: source.dng, record: model.record(for: assetID), style: style,
                              adjustments: adjustments) { ok in
            exporting = false
            if ok { dismiss() }
        }
    }
}

private final class ExportFiles: Identifiable {
    let id = UUID()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        "export-" + UUID().uuidString, isDirectory: true)
    var urls: [URL] = []

    deinit { try? FileManager.default.removeItem(at: directory) }
}

/// 系统分享面板（用来“存储到文件”）
private struct ShareSheet: UIViewControllerRepresentable {
    let files: ExportFiles
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let vc = UIActivityViewController(activityItems: files.urls, applicationActivities: nil)
        vc.completionWithItemsHandler = { [files] _, _, _, _ in
            withExtendedLifetime(files) {}
        }
        return vc
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
