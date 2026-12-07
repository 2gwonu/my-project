import AVFoundation
import Combine
import CoreImage
import Photos
import SwiftUI
import UIKit

@MainActor
final class CameraViewModel: ObservableObject {
    enum Phase: Equatable {
        case checking
        case denied
        case preparing
        case ready
        case failed(String)
    }

    // MARK: 状态
    @Published var phase: Phase = .checking
    @Published var lenses: [LensOption] = []
    @Published var currentLens: LensKind = .wide
    @Published var lensSwitching = false
    @Published var biasRange: ClosedRange<Float> = -2...2
    @Published var exposureBias: Float = 0 {
        didSet {
            guard exposureBias != oldValue else { return }
            camera.setExposureBias(exposureBias)
            pushPreviewState()
        }
    }
    @Published var histogram: [Float] = []
    @Published var styles: [FilmStyle] = [.original]
    @Published var stylesLoaded = false
    @Published var selectedStyleID: String = FilmStyle.originalID
    @Published var adjustments: StyleAdjustments = FilmStyleDefaults.original {
        didSet {
            guard !applyingSelection, adjustments != oldValue else { return }
            adjustmentStore.set(adjustments, for: selectedStyleID)
            pushPreviewState()
        }
    }
    @Published var styleThumbnails: [String: CGImage] = [:]
    @Published var lastThumbnail: UIImage?
    @Published var processingCount = 0
    @Published var toast: String?
    @Published var shutterFlash = false
    @Published var recentAssetIDs: [String] = []
    @Published var styleProblems: [String] = []
    @Published var calibrationSamples = 0
    /// 当前实际拍摄格式（显示在顶栏）
    @Published var rawIsProRAW = false
    @Published var rawPixels = 12_000_000

    let settings: AppSettings
    let kernelError: String? = KernelLibrary.errorMessage

    // MARK: 内部
    let previewContext: CIContext
    let camera: CameraController
    private let lutStore = LUTStore.shared
    private let adjustmentStore = StyleAdjustmentStore()
    private let calibrationStore = CalibrationStore()
    private let records = CaptureRecordStore()
    private let developer = RAWDeveloper()
    private let developQueue = DispatchQueue(label: "zs.develop", qos: .userInitiated)
    private let thumbnailRenderer = ThumbnailRenderer()
    private var applyingSelection = false
    private var cancellables = Set<AnyCancellable>()
    private var toastTask: Task<Void, Never>?
    private var started = false

    init() {
        settings = AppSettings()
        let ctx = GPU.makeContext()
        previewContext = ctx
        camera = CameraController(preview: PreviewProcessor(context: ctx))
        recentAssetIDs = records.ids
        calibrationSamples = calibrationStore.totalSamples
        wireCamera()
        let cam = camera
        settings.$proRAW48
            .removeDuplicates()
            .sink { cam.setProRAW48($0) }
            .store(in: &cancellables)
        settings.objectWillChange
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.pushPreviewState() }
            }
            .store(in: &cancellables)
    }

    // MARK: - 计算属性

    /// 顶栏的格式标记，例如“RAW 12MP”“ProRAW 48MP”；2x 裁切按裁切后的像素算
    var captureBadge: String {
        let crop = Double(currentLens.cropFactor)
        let mp = Int((Double(rawPixels) / (crop * crop) / 1_000_000).rounded())
        return (rawIsProRAW ? "ProRAW " : "RAW ") + "\(mp)MP"
    }

    var selectedStyle: FilmStyle {
        styles.first { $0.id == selectedStyleID } ?? .original
    }

    var styleGroups: [StyleGroup] {
        StyleCategory.allCases.compactMap { cat in
            let s = styles.filter { $0.category == cat }
            return s.isEmpty ? nil : StyleGroup(category: cat, styles: s)
        }
    }

    var importedStyles: [FilmStyle] { styles.filter { $0.category == .imported } }

    var bundledLUTCount: Int { styles.filter { if case .bundled = $0.source { return true } else { return false } }.count }

    // MARK: - 启动

    func start() {
        guard !started else { return }
        started = true
        loadStyles()
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            beginCamera()
        case .notDetermined:
            Task {
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if granted { self.beginCamera() } else { self.phase = .denied }
            }
        default:
            phase = .denied
        }
    }

    private func beginCamera() {
        phase = .preparing
        pushPreviewState()
        camera.start()
        PhotoLibraryService.requestAuthorization { status in
            if status != .authorized && status != .limited {
                Task { @MainActor [weak self] in
                    self?.showToast("没有相册读写权限：照片将无法保存，请在系统设置中允许。")
                }
            }
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        guard started, self.phase == .ready || self.phase == .preparing else { return }
        switch phase {
        case .active: camera.start()
        case .background: camera.stop()
        default: break
        }
    }

    private func wireCamera() {
        camera.onReady = { [weak self] lenses, range, kind in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lenses = lenses
                self.biasRange = range
                self.currentLens = kind
                self.phase = .ready
                self.pushPreviewState()
            }
        }
        camera.onLensChanged = { [weak self] kind, ok, range in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentLens = kind
                self.biasRange = range
                self.lensSwitching = false
                if !ok { self.showToast("切换镜头失败") }
                self.pushPreviewState()
            }
        }
        camera.onError = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.phase = .failed(message)
            }
        }
        camera.onShutter = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.shutterFlash = true
                try? await Task.sleep(nanoseconds: 120_000_000)
                self.shutterFlash = false
            }
        }
        camera.onCaptureInfo = { [weak self] isProRAW, pixels in
            Task { @MainActor [weak self] in
                self?.rawIsProRAW = isProRAW
                self?.rawPixels = pixels
            }
        }
        camera.onNotice = { [weak self] message in
            Task { @MainActor [weak self] in
                self?.showToast(message)
            }
        }
        camera.onRAW = { [weak self] result in
            Task { @MainActor [weak self] in
                self?.handleRAW(result)
            }
        }
        camera.preview.onHistogram = { [weak self] bins in
            Task { @MainActor [weak self] in
                guard let self, self.settings.showHistogram else { return }
                self.histogram = bins
            }
        }
        camera.preview.onThumbnailSource = { [weak self] image, frame in
            Task { @MainActor [weak self] in
                self?.renderThumbnails(source: image, frame: frame)
            }
        }
    }

    // MARK: - 风格

    func loadStyles(selecting idToSelect: String? = nil) {
        let store = lutStore
        Task.detached(priority: .userInitiated) {
            let result = StyleLibrary.loadAll(store: store)
            await MainActor.run {
                self.styles = result.styles
                self.styleProblems = result.problems
                self.stylesLoaded = true
                let saved = idToSelect ?? UserDefaults.standard.string(forKey: "selectedStyleID") ?? FilmStyle.originalID
                let id = result.styles.contains { $0.id == saved } ? saved : FilmStyle.originalID
                self.select(styleID: id)
            }
        }
    }

    func select(styleID: String) {
        applyingSelection = true
        selectedStyleID = styleID
        adjustments = adjustmentStore.adjustments(for: selectedStyle)
        applyingSelection = false
        UserDefaults.standard.set(styleID, forKey: "selectedStyleID")
        pushPreviewState()
    }

    func resetAdjustments() {
        adjustmentStore.reset(id: selectedStyleID)
        applyingSelection = true
        adjustments = selectedStyle.defaults
        applyingSelection = false
        pushPreviewState()
    }

    func look(for style: FilmStyle, adjustments a: StyleAdjustments) -> LookParameters {
        LookParameters(lut: lutStore.baked(for: style, adjustments: a),
                       grain: a.grain,
                       grainSize: a.grainSize,
                       halation: a.halation,
                       vignette: a.vignette,
                       exposureEV: a.exposure,
                       contrast: a.contrast,
                       saturation: a.saturation,
                       temperature: a.temperature)
    }

    func pushPreviewState() {
        let state = PreviewState(
            look: look(for: selectedStyle, adjustments: adjustments),
            biasEV: exposureBias,
            crop: currentLens.cropFactor,
            autoBrightness: settings.autoBrightness,
            wbStrength: Float(settings.wbStrength),
            grainEnabled: settings.previewGrain,
            calibration: settings.previewCalibration ? calibrationStore.curve(for: currentLens.calibrationKey) : nil
        )
        camera.preview.update(state)
    }

    private func renderThumbnails(source: CIImage, frame: FrameParameters) {
        var looks: [(String, LookParameters)] = []
        for style in styles {
            looks.append((style.id, look(for: style, adjustments: adjustmentStore.adjustments(for: style))))
        }
        thumbnailRenderer.render(source: source, frame: frame, looks: looks) { result in
            Task { @MainActor [weak self] in
                self?.styleThumbnails = result
            }
        }
    }

    // MARK: - 导入 LUT

    func importLUT(from url: URL) {
        let store = lutStore
        Task.detached(priority: .userInitiated) {
            do {
                let style = try StyleLibrary.importLUT(from: url, store: store)
                await MainActor.run {
                    self.styles = StyleLibrary.sorted(self.styles + [style])
                    self.select(styleID: style.id)
                    self.showToast("已导入「\(style.name)」")
                }
            } catch {
                let message = error.localizedDescription
                await MainActor.run {
                    self.showToast("导入失败：\(message)")
                }
            }
        }
    }

    func renameStyle(id: String, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let i = styles.firstIndex(where: { $0.id == id }) else { return }
        StyleLibrary.rename(styleID: id, to: trimmed)
        styles[i].name = trimmed
        styles = StyleLibrary.sorted(styles)
    }

    func deleteStyle(id: String) {
        StyleLibrary.delete(styleID: id, store: lutStore)
        adjustmentStore.reset(id: id)
        styles.removeAll { $0.id == id }
        styleThumbnails[id] = nil
        if selectedStyleID == id { select(styleID: FilmStyle.originalID) }
    }

    // MARK: - 镜头 / 对焦

    func selectLens(_ kind: LensKind) {
        guard kind != currentLens, !lensSwitching else { return }
        if kind.physical != currentLens.physical { lensSwitching = true }
        camera.select(lens: kind)
    }

    /// normalized：取景框内的归一化坐标（0…1，左上为原点）
    func focus(atNormalized p: CGPoint) {
        let c = currentLens.cropFactor
        let x = 0.5 + (p.x - 0.5) / c
        let y = 0.5 + (p.y - 0.5) / c
        // 竖屏 + 后置摄像头：设备坐标 = (y, 1 - x)
        camera.focus(at: CGPoint(x: y, y: 1 - x))
    }

    // MARK: - 拍摄

    func shutter() {
        guard phase == .ready, !lensSwitching else { return }
        let style = selectedStyle
        let context = CaptureContext(
            look: look(for: style, adjustments: adjustments),
            styleID: style.id,
            styleName: style.name,
            biasEV: exposureBias,
            lens: currentLens,
            previewStats: camera.preview.currentStats,
            settings: settings.processing,
            isMonochrome: style.isMonochrome || style.category == .blackWhite
        )
        processingCount += 1
        camera.capture(context: context)
    }

    private func handleRAW(_ result: Result<CapturedRAW, Error>) {
        switch result {
        case .failure(let error):
            processingCount = max(0, processingCount - 1)
            showToast("拍摄失败：\(error.localizedDescription)")
        case .success(let raw):
            let developer = self.developer
            let ctx = raw.context
            developQueue.async {
                do {
                    let res = try developer.develop(dng: raw.dng, look: ctx.look, biasEV: ctx.biasEV,
                                                    crop: ctx.lens.cropFactor, settings: ctx.settings)
                    guard let encoded = res.encoded else { throw DevelopError.encodeFailed }
                    let thumb = res.thumbnail
                    let stats = res.stats
                    PhotoLibraryService.save(encoded: encoded, uti: res.uti,
                                             dng: ctx.settings.saveDNG ? raw.dng : nil) { saveResult in
                        Task { @MainActor [weak self] in
                            self?.finishCapture(saveResult: saveResult, thumbnail: thumb, stats: stats, context: ctx)
                        }
                    }
                } catch {
                    let message = error.localizedDescription
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.processingCount = max(0, self.processingCount - 1)
                        self.showToast("冲洗失败：\(message)")
                    }
                }
            }
        }
    }

    private func finishCapture(saveResult: Result<SavedAsset, Error>, thumbnail: CGImage?,
                               stats: ImageStats?, context: CaptureContext) {
        processingCount = max(0, processingCount - 1)
        if let thumbnail { lastThumbnail = UIImage(cgImage: thumbnail) }

        switch saveResult {
        case .success(let saved):
            let wantedDNG = context.settings.saveDNG
            records.add(id: saved.id, record: CaptureRecord(biasEV: context.biasEV, lens: context.lens.rawValue,
                                                            styleName: context.styleName,
                                                            hasDNG: wantedDNG && !saved.dngFailed, date: Date(),
                                                            dngAssetID: saved.dngAssetID))
            recentAssetIDs = records.ids
            if wantedDNG && saved.dngFailed {
                showToast("照片已保存，但 DNG 原片没能保存：\(saved.pairError ?? "未知错误")")
            } else if saved.dngSeparate {
                showToast("DNG 无法和照片合并，已单独存为一张：\(saved.pairError ?? "")")
            }
        case .failure(let error):
            showToast(error.localizedDescription)
        }

        // 自动校准：比较拍照那一刻的取景帧和成片
        if let preview = context.previewStats, let final = stats {
            calibrationStore.update(lensKey: context.lens.calibrationKey, preview: preview, final: final,
                                    updateColor: !context.isMonochrome)
            calibrationSamples = calibrationStore.totalSamples
            pushPreviewState()
        }
    }

    func resetCalibration() {
        calibrationStore.reset()
        calibrationSamples = 0
        pushPreviewState()
        showToast("取景校准已重置")
    }

    // MARK: - 重新冲洗

    func record(for id: String) -> CaptureRecord? { records.record(for: id) }

    func removeMissingAsset(id: String) {
        records.remove(id: id)
        recentAssetIDs = records.ids
    }

    /// 快速预览（小尺寸）
    func previewRedevelop(dng: Data, record: CaptureRecord?, style: FilmStyle, adjustments a: StyleAdjustments,
                          completion: @escaping @MainActor (CGImage?) -> Void) {
        let look = self.look(for: style, adjustments: a)
        let settings = self.settings.processing
        let lens = LensKind(rawValue: record?.lens ?? "") ?? .wide
        let bias = record?.biasEV ?? 0
        let developer = self.developer
        developQueue.async {
            let res = try? developer.develop(dng: dng, look: look, biasEV: bias, crop: lens.cropFactor,
                                             settings: settings, scale: 0.35, encode: false)
            let image = res?.image
            Task { @MainActor in completion(image) }
        }
    }

    /// 导出新的 JPEG/HEIC（不影响原图）
    func exportRedevelop(dng: Data, record: CaptureRecord?, style: FilmStyle, adjustments a: StyleAdjustments,
                         completion: @escaping @MainActor (Bool) -> Void) {
        let look = self.look(for: style, adjustments: a)
        let settings = self.settings.processing
        let lens = LensKind(rawValue: record?.lens ?? "") ?? .wide
        let bias = record?.biasEV ?? 0
        let developer = self.developer
        processingCount += 1
        developQueue.async {
            do {
                let res = try developer.develop(dng: dng, look: look, biasEV: bias, crop: lens.cropFactor,
                                                settings: settings)
                guard let encoded = res.encoded else { throw DevelopError.encodeFailed }
                let thumb = res.thumbnail
                PhotoLibraryService.save(encoded: encoded, uti: res.uti, dng: nil) { saveResult in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.processingCount = max(0, self.processingCount - 1)
                        switch saveResult {
                        case .success(let saved):
                            self.records.add(id: saved.id, record: CaptureRecord(biasEV: bias, lens: lens.rawValue,
                                                                           styleName: style.name, hasDNG: false,
                                                                           date: Date()))
                            self.recentAssetIDs = self.records.ids
                            if let thumb { self.lastThumbnail = UIImage(cgImage: thumb) }
                            self.showToast("已导出新照片（\(style.name)）")
                            completion(true)
                        case .failure(let error):
                            self.showToast(error.localizedDescription)
                            completion(false)
                        }
                    }
                }
            } catch {
                let message = error.localizedDescription
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.processingCount = max(0, self.processingCount - 1)
                    self.showToast("导出失败：\(message)")
                    completion(false)
                }
            }
        }
    }

    // MARK: - 提示

    func showToast(_ message: String) {
        toast = message
        toastTask?.cancel()
        toastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if !Task.isCancelled { self?.toast = nil }
        }
    }
}
