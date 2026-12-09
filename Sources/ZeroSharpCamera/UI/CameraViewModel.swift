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
    /// 当前用的物理镜头（.ultraWide / .wide / .tele）
    @Published var currentLens: LensKind = .wide
    /// 取景倍率（相对主摄）：0.5…最大，连续可调。超出当前镜头的部分用中心裁切
    @Published private(set) var zoom: CGFloat = 1
    /// 换镜头期间又要求了别的镜头：换完再接着换
    private var pendingLens: LensKind?

    // MARK: 省电：看不见的东西不算
    /// 要不要从取景画面抓一帧给风格抽屉（抓到一帧就自动关掉）
    var thumbnailsWanted = false { didSet { if thumbnailsWanted != oldValue { pushPreviewState() } } }
    /// 取景框被设置页挡住（暂停取景处理）
    var previewPaused = false { didSet { if previewPaused != oldValue { pushPreviewState() } } }
    /// 照片查看器打开：相机整个停掉（和系统相机一样），关掉后再启动
    var viewerOpen = false {
        didSet {
            guard viewerOpen != oldValue, started, phase == .ready || phase == .preparing else { return }
            if viewerOpen { camera.stop() } else { camera.start() }
        }
    }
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

    // MARK: 风格抽屉的样张
    enum StyleSampleMode: String { case viewfinder, reference }
    /// 取景：打开抽屉那一刻的取景画面（定格，不实时刷新）；样张：用户自选的一张照片
    @Published var sampleMode: StyleSampleMode =
        StyleSampleMode(rawValue: UserDefaults.standard.string(forKey: "styleSampleMode") ?? "") ?? .viewfinder {
        didSet {
            guard sampleMode != oldValue else { return }
            UserDefaults.standard.set(sampleMode.rawValue, forKey: "styleSampleMode")
            refreshStyleSamples(newSnapshot: true)
        }
    }
    /// 样张大图：当前风格 / 原片（按住对比）
    @Published private(set) var referenceLarge: CGImage?
    @Published private(set) var referenceOriginalLarge: CGImage?
    @Published private(set) var hasReference = StyleReference.exists
    @Published private(set) var loadingReference = false
    private var drawerOpen = false
    private var viewfinderSample: (image: CIImage, frame: FrameParameters)?
    private var referenceSample: StyleReference.Sources?
    private var sampleRenderScheduled = false
    private lazy var sampleContext = GPU.makeContext()
    @Published var lastThumbnail: UIImage?
    @Published var processingCount = 0
    @Published var toast: String?
    @Published var shutterFlash = false
    /// 实时曝光读数（单独的对象：每秒刷新几次，只让读数那一小块界面重绘）
    let readout = LiveReadout()
    @Published var recentAssetIDs: [String] = []
    @Published var styleProblems: [String] = []
    @Published var calibrationSamples = 0
    /// 点按测光中：亮度由相机对点按位置的测光决定（画面明显变化后自动回到整体测光）
    @Published var spotMetering = false
    /// 当前实际拍摄格式（显示在顶栏）
    @Published var rawIsProRAW = false
    @Published var rawPixels = 12_000_000
    /// 相机被打断时的说明（来电、其他 App 占用、过热）
    @Published var interruption: String?
    /// 快门就绪（系统 AVCapturePhotoOutputReadinessCoordinator 给出）
    @Published var shutterReady = true
    /// 高光保护当前自动压暗了多少（EV，≤ 0）
    /// 拍摄时额外少曝光的量（≤ 0）= 胶片宽容度预留 + 高光保护
    @Published var highlightBias: Float = 0
    /// 当前风格要求的胶片宽容度预留（EV，≥ 0）
    @Published private(set) var filmHeadroom: Float = 0
    /// 高光保护是否在宽容度预留之外又额外压暗了（界面上用橙色提示）
    var highlightGuardActive: Bool { highlightBias < -(filmHeadroom + 0.05) }

    // MARK: 白平衡
    /// 当前白平衡方式（每次打开 App 都从“自动”开始，免得忘了关预设）
    @Published private(set) var wbChoice: WBChoice = .auto
    /// 手动色温（K）/ 色调，会记住
    @Published var manualKelvin: Float = UserDefaults.standard.object(forKey: "manualKelvin") as? Float ?? 5200 {
        didSet {
            guard manualKelvin != oldValue else { return }
            UserDefaults.standard.set(manualKelvin, forKey: "manualKelvin")
            if wbChoice == .manual { camera.setWhiteBalance(.kelvin(temperature: manualKelvin, tint: manualTint)) }
        }
    }
    @Published var manualTint: Float = UserDefaults.standard.object(forKey: "manualTint") as? Float ?? 0 {
        didSet {
            guard manualTint != oldValue else { return }
            UserDefaults.standard.set(manualTint, forKey: "manualTint")
            if wbChoice == .manual { camera.setWhiteBalance(.kelvin(temperature: manualKelvin, tint: manualTint)) }
        }
    }
    /// 相机当前白平衡对应的色温（系统测得的光源；锁定/预设/手动时就是设定值）
    @Published var measuredKelvin: Float = 0
    /// 锁定时一起锁住的 App 去偏色量
    private var lockedCorrection: SIMD3<Float>?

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
        // 高光优先测光：需要自动亮度把成片亮度补回来，所以两个都打开才生效
        settings.$highlightProtect
            .combineLatest(settings.$autoBrightness)
            .map { $0 && $1 }
            .removeDuplicates()
            .sink { cam.setHighlightProtection($0) }
            .store(in: &cancellables)
        settings.$nativeFilm
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.prewarmLUTs() }
            }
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
        let crop = Double(self.crop)
        let mp = Int((Double(rawPixels) / (crop * crop) / 1_000_000).rounded())
        return (rawIsProRAW ? "ProRAW " : "RAW ") + "\(mp)MP"
    }

    /// 物理镜头的基础倍率
    func baseZoom(_ kind: LensKind) -> CGFloat {
        lenses.first { $0.kind == kind.physical }?.zoom ?? (kind.physical == .ultraWide ? 0.5 : 1)
    }

    /// 当前镜头上的中心裁切倍数（≥ 1）
    var crop: CGFloat { max(1, zoom / baseZoom(currentLens)) }

    var minZoom: CGFloat { lenses.map(\.zoom).min() ?? 1 }
    /// 最大倍率：最长焦镜头再裁 3 倍（至少 4 倍）。越往上像素越少（裁切不插值放大）
    var maxZoom: CGFloat { max((lenses.map(\.zoom).max() ?? 1) * 3, 4) }

    /// 这个倍率下最合适的物理镜头：基础倍率不超过它的最长焦那颗
    func bestLens(for z: CGFloat) -> LensKind {
        let physical = lenses.filter { $0.kind == $0.kind.physical }
        let fit = physical.filter { $0.zoom <= z + 0.001 }.max { $0.zoom < $1.zoom }
        return fit?.kind ?? physical.min { $0.zoom < $1.zoom }?.kind ?? .wide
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
        case .active: if !viewerOpen { camera.start() }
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
                self.currentLens = kind.physical
                self.zoom = self.baseZoom(kind)
                self.phase = .ready
                self.pushPreviewState()
            }
        }
        camera.onLensChanged = { [weak self] kind, ok, range in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.currentLens = kind.physical
                self.biasRange = range
                self.lensSwitching = false
                if !ok {
                    self.pendingLens = nil
                    self.showToast("切换镜头失败")
                } else if let next = self.pendingLens {
                    self.pendingLens = nil
                    self.requestLens(next)
                }
                // 已经换到新镜头，但倍率比它的基础倍率还小（例如继续往广角缩），再换一次
                if ok, self.zoom < self.baseZoom(self.currentLens) - 0.001 {
                    self.requestLens(self.bestLens(for: self.zoom))
                }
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
        camera.onWhiteBalanceInfo = { [weak self] temperature, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 变化超过 50K 才刷新界面
                if abs(self.measuredKelvin - temperature) >= 50 { self.measuredKelvin = temperature }
            }
        }
        camera.onInterruption = { [weak self] message in
            Task { @MainActor [weak self] in self?.interruption = message }
        }
        camera.onHighlightBias = { [weak self] bias in
            Task { @MainActor [weak self] in self?.highlightBias = bias }
        }
        camera.onExposureReadout = { [weak self] iso, time, aperture in
            Task { @MainActor [weak self] in self?.readout.update(iso: iso, time: time, aperture: aperture) }
        }
        camera.onSpotMetering = { [weak self] on in
            Task { @MainActor [weak self] in
                guard let self, self.spotMetering != on else { return }
                self.spotMetering = on
                self.pushPreviewState()
            }
        }
        camera.onShutterReady = { [weak self] ready in
            Task { @MainActor [weak self] in self?.shutterReady = ready }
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
                self?.receiveViewfinderSample(image, frame)
            }
        }
    }

    // MARK: - 白平衡

    func setWhiteBalance(_ choice: WBChoice) {
        guard choice != wbChoice else { return }
        switch choice {
        case .auto:
            lockedCorrection = nil
            camera.setWhiteBalance(.auto)
        case .locked:
            // 相机增益锁在当前值；App 的去偏色也锁在取景框此刻的量，画面不会跳
            lockedCorrection = settings.wbStrength > 0.001 ? camera.preview.currentWBCorrection : AutoWhiteBalance.identity
            camera.setWhiteBalance(.lockCurrent)
        case .preset(let p):
            lockedCorrection = nil
            camera.setWhiteBalance(.kelvin(temperature: p.kelvin, tint: 0))
        case .manual:
            lockedCorrection = nil
            camera.setWhiteBalance(.kelvin(temperature: manualKelvin, tint: manualTint))
        }
        wbChoice = choice
        pushPreviewState()
    }

    /// 非自动时使用的固定校正：锁定 = 锁住的去偏色量；预设/手动 = 不校正（完全按设定的色温）
    var wbFixed: SIMD3<Float>? {
        switch wbChoice {
        case .auto: return nil
        case .locked: return lockedCorrection ?? AutoWhiteBalance.identity
        case .preset, .manual: return AutoWhiteBalance.identity
        }
    }

    /// 顶栏白平衡按钮上的文字
    var wbBadge: String {
        switch wbChoice {
        case .auto: return "自动"
        case .locked: return measuredKelvin > 0 ? "锁 \(Self.kelvinText(measuredKelvin))" : "锁定"
        case .preset(let p): return p.title
        case .manual: return Self.kelvinText(manualKelvin)
        }
    }

    static func kelvinText(_ k: Float) -> String {
        "\(Int((k / 50).rounded()) * 50)K"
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
                self.prewarmLUTs()
            }
        }
    }

    /// 在后台先把所有风格的 LUT 烘焙好，第一次打开风格抽屉时不卡
    func prewarmLUTs() {
        let store = lutStore
        let native = settings.nativeFilm
        let jobs = styles.map { ($0, adjustmentStore.adjustments(for: $0)) }
        Task.detached(priority: .utility) {
            for (style, a) in jobs {
                _ = store.baked(for: style, adjustments: a, useNative: native)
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
        LookParameters(lut: lutStore.baked(for: style, adjustments: a, useNative: settings.nativeFilm),
                       grain: a.grain,
                       grainSize: a.grainSize,
                       halation: a.halation,
                       vignette: a.vignette,
                       exposureEV: a.exposure,
                       contrast: a.contrast,
                       saturation: a.saturation,
                       temperature: a.temperature)
    }

    private var lastFilmHeadroom: Float = -1

    /// 当前风格需要的宽容度预留（只有原生算法的负片 / 黑白负片才有）
    private func updateFilmHeadroom() {
        let h = settings.nativeFilm ? (selectedStyle.native?.captureHeadroom ?? 0) : 0
        guard h != lastFilmHeadroom else { return }
        lastFilmHeadroom = h
        filmHeadroom = h
        camera.setFilmHeadroom(h)
    }

    func pushPreviewState() {
        updateFilmHeadroom()
        if drawerOpen { scheduleSampleRender() }
        let state = PreviewState(
            look: look(for: selectedStyle, adjustments: adjustments),
            biasEV: exposureBias,
            crop: crop,
            autoBrightness: settings.autoBrightness && !spotMetering,
            wbStrength: Float(settings.wbStrength),
            wbFixed: wbFixed,
            grainEnabled: settings.previewGrain,
            calibration: settings.previewCalibration ? calibrationStore.curve(for: currentLens.calibrationKey) : nil,
            exposureOffsets: settings.previewCalibration ? calibrationStore.exposureTable(for: currentLens.calibrationKey) : nil,
            showHistogram: settings.showHistogram,
            wantsThumbnails: thumbnailsWanted,
            paused: previewPaused,
            measureHighlights: settings.highlightProtect && settings.autoBrightness,
            zebra: settings.zebra
        )
        camera.preview.update(state)
    }

    // MARK: - 风格抽屉的样张

    func setDrawerOpen(_ open: Bool) {
        drawerOpen = open
        if open {
            refreshStyleSamples(newSnapshot: true)
        } else {
            thumbnailsWanted = false
        }
    }

    /// newSnapshot：取景模式下重新定格一帧
    func refreshStyleSamples(newSnapshot: Bool = false) {
        guard drawerOpen else { return }
        switch sampleMode {
        case .viewfinder:
            if newSnapshot || viewfinderSample == nil {
                thumbnailsWanted = true
            } else {
                scheduleSampleRender()
            }
        case .reference:
            thumbnailsWanted = false
            if referenceSample == nil && hasReference {
                loadReference()
            } else {
                scheduleSampleRender()
            }
        }
    }

    private func receiveViewfinderSample(_ image: CIImage, _ frame: FrameParameters) {
        guard thumbnailsWanted else { return }
        thumbnailsWanted = false      // 定格：只要这一帧
        viewfinderSample = (image, frame)
        scheduleSampleRender()
    }

    /// 合并短时间内的多次请求（拖滑块时不会每一下都重渲染）
    private func scheduleSampleRender() {
        guard drawerOpen, !sampleRenderScheduled else { return }
        sampleRenderScheduled = true
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self else { return }
            self.sampleRenderScheduled = false
            self.renderStyleSamples()
        }
    }

    private func renderStyleSamples() {
        guard drawerOpen else { return }
        let mode = sampleMode
        let source: (image: CIImage, frame: FrameParameters)?
        switch mode {
        case .viewfinder: source = viewfinderSample
        case .reference: source = referenceSample.map { (image: $0.small, frame: $0.frame) }
        }
        guard let source else { return }
        var jobs: [ThumbnailRenderer.Job] = styles.map { style in
            ThumbnailRenderer.Job(key: style.id, source: source.image, frame: source.frame,
                                  look: look(for: style, adjustments: adjustmentStore.adjustments(for: style)))
        }
        if mode == .reference, let ref = referenceSample {
            var withGrain = ref.frame
            withGrain.grainEnabled = true
            jobs.append(ThumbnailRenderer.Job(key: "big:selected", source: ref.large, frame: withGrain,
                                              look: look(for: selectedStyle, adjustments: adjustments)))
            jobs.append(ThumbnailRenderer.Job(key: "big:original", source: ref.large, frame: ref.frame,
                                              look: look(for: .original, adjustments: FilmStyleDefaults.original)))
        }
        thumbnailRenderer.render(jobs) { result in
            Task { @MainActor [weak self] in
                guard let self, self.sampleMode == mode else { return }
                var thumbs = result
                let selected = thumbs.removeValue(forKey: "big:selected")
                let original = thumbs.removeValue(forKey: "big:original")
                self.styleThumbnails = thumbs
                if mode == .reference {
                    self.referenceLarge = selected
                    self.referenceOriginalLarge = original
                }
            }
        }
    }

    private func loadReference() {
        guard !loadingReference else { return }
        loadingReference = true
        let ctx = sampleContext
        Task.detached(priority: .userInitiated) {
            let sources = StyleReference.loadSources(context: ctx)
            await MainActor.run {
                self.loadingReference = false
                self.referenceSample = sources
                self.hasReference = sources != nil
                self.scheduleSampleRender()
            }
        }
    }

    /// 从相册选了一张样张
    func setReference(data: Data) {
        loadingReference = true
        let ctx = sampleContext
        Task.detached(priority: .userInitiated) {
            var sources: StyleReference.Sources?
            do {
                try StyleReference.save(data)
                sources = StyleReference.loadSources(context: ctx)
            } catch {
                sources = nil
            }
            await MainActor.run {
                self.loadingReference = false
                guard let sources else {
                    self.showToast("无法读取这张照片")
                    return
                }
                self.referenceSample = sources
                self.hasReference = true
                self.referenceLarge = nil
                self.referenceOriginalLarge = nil
                if self.sampleMode != .reference {
                    self.sampleMode = .reference
                } else {
                    self.scheduleSampleRender()
                }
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

    /// 点镜头按钮（0.5 / 1 / 2 / 3）
    func selectLens(_ option: LensOption) {
        setZoom(option.zoom, interactive: false)
    }

    /// 改倍率。interactive = 正在双指缩放：只要当前镜头还能裁出这个倍率就先不换镜头（画面连续不卡），
    /// 松手后再换到最合适的镜头；当前镜头裁不出来（往广角缩）时立刻换。
    func setZoom(_ z: CGFloat, interactive: Bool) {
        let clamped = min(max(z, minZoom), maxZoom)
        guard abs(clamped - zoom) > 0.0005 || !interactive else { return }
        zoom = clamped
        let best = bestLens(for: clamped)
        if clamped < baseZoom(currentLens) - 0.001 || (!interactive && best != currentLens) {
            requestLens(best)
        }
        pushPreviewState()
    }

    /// 双指缩放结束：换到最合适的镜头
    func endZoomGesture() {
        let best = bestLens(for: zoom)
        if best != currentLens { requestLens(best) }
    }

    private func requestLens(_ kind: LensKind) {
        let target = kind.physical
        if lensSwitching {
            pendingLens = target
            return
        }
        guard target != currentLens else { return }
        lensSwitching = true
        camera.select(lens: target)
    }

    /// 镜头按钮上显示的文字：当前所在的那颗按钮显示实际倍率（例如 1.4×）
    func lensButtonLabel(_ option: LensOption) -> String {
        guard isActive(option) else { return option.label }
        let z = zoom
        if abs(z - z.rounded()) < 0.05 { return "\(Int(z.rounded()))×" }
        return String(format: "%.1f×", z)
    }

    /// 当前倍率落在哪颗按钮上（按钮倍率 ≤ 当前倍率的最大那个）
    func isActive(_ option: LensOption) -> Bool {
        let candidates = lenses.filter { $0.zoom <= zoom + 0.001 }
        let active = candidates.max { $0.zoom < $1.zoom } ?? lenses.min { $0.zoom < $1.zoom }
        return active?.id == option.id
    }

    /// normalized：取景框内的归一化坐标（0…1，左上为原点）
    /// meter：false = 只对焦（点按）；true = 对焦 + 以这一点测光（长按）
    func focus(atNormalized p: CGPoint, meter: Bool) {
        let c = crop
        let x = 0.5 + (p.x - 0.5) / c
        let y = 0.5 + (p.y - 0.5) / c
        // 竖屏 + 后置摄像头：设备坐标 = (y, 1 - x)
        camera.focus(at: CGPoint(x: y, y: 1 - x), meter: meter)
    }

    func resetMetering() {
        camera.resetMetering()
    }

    // MARK: - 拍摄

    /// 快门现在能不能按
    var canShoot: Bool { phase == .ready && !lensSwitching && shutterReady && interruption == nil }

    func shutter() {
        guard canShoot else { return }
        let style = selectedStyle
        var processing = settings.processing
        processing.wbFixed = wbFixed
        // 点按测光时以相机对那一点的测光为准，成片不再做自动亮度（和取景框一致）
        if spotMetering { processing.autoBrightness = false }
        processing.captureOffset = min(highlightBias, 0)
        let context = CaptureContext(
            look: look(for: style, adjustments: adjustments),
            styleID: style.id,
            styleName: style.name,
            biasEV: exposureBias,
            lens: currentLens,
            crop: crop,
            previewStats: camera.preview.currentStats,
            exposureKey: camera.preview.currentExposureKey,
            settings: processing,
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
                                                    crop: ctx.crop, settings: ctx.settings)
                    guard let encoded = res.encoded else { throw DevelopError.encodeFailed }
                    let thumb = res.thumbnail
                    let stats = res.stats
                    let wb = res.wbGains
                    let neutral = res.wbNeutral
                    let totalBytes = encoded.count + (ctx.settings.saveDNG ? raw.dng.count : 0)
                    Task { @MainActor [weak self] in self?.settings.recordPhotoSize(bytes: totalBytes) }
                    PhotoLibraryService.save(encoded: encoded, uti: res.uti,
                                             dng: ctx.settings.saveDNG ? raw.dng : nil) { saveResult in
                        Task { @MainActor [weak self] in
                            self?.finishCapture(saveResult: saveResult, thumbnail: thumb, stats: stats, wbGains: wb,
                                                wbNeutral: neutral, context: ctx)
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
                               stats: ImageStats?, wbGains: SIMD3<Float>, wbNeutral: SIMD2<Float>?,
                               context: CaptureContext) {
        processingCount = max(0, processingCount - 1)
        if let thumbnail { lastThumbnail = UIImage(cgImage: thumbnail) }

        switch saveResult {
        case .success(let saved):
            let wantedDNG = context.settings.saveDNG
            records.add(id: saved.id, record: CaptureRecord(biasEV: context.biasEV, lens: context.lens.rawValue,
                                                            crop: Double(context.crop),
                                                            styleName: context.styleName,
                                                            hasDNG: wantedDNG && !saved.dngFailed, date: Date(),
                                                            dngAssetID: saved.dngAssetID,
                                                            wbGains: [wbGains.x, wbGains.y, wbGains.z],
                                                            wbNeutral: wbNeutral.map { [$0.x, $0.y] },
                                                            spotMetered: context.settings.autoBrightness ? nil : (settings.autoBrightness ? true : nil),
                                                            captureOffset: context.settings.captureOffset))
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
        if settings.previewCalibration, let preview = context.previewStats, let final = stats {
            let lensKey = context.lens.calibrationKey
            // 先看曝光差：暗处取景视频被系统额外提亮时，差的是曝光，记进按光线分档的曝光修正表，
            // 不进校准曲线（否则会把正常光线下的取景也带暗）
            var exposureMismatch = false
            // 点按测光的照片不参与（那时取景框和成片的亮度都由相机测光决定，不是这里要修的问题）
            let spotMetered = !context.settings.autoBrightness && settings.autoBrightness
            if !spotMetered, let key = context.exposureKey,
               let delta = CalibrationStore.exposureDelta(preview: preview, final: final) {
                exposureMismatch = calibrationStore.updateExposure(lensKey: lensKey, exposureKey: key, delta: delta)
            }
            if !exposureMismatch {
                calibrationStore.update(lensKey: lensKey, preview: preview, final: final,
                                        updateColor: !context.isMonochrome)
            }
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

    /// 重新冲洗用的设置：沿用原片拍摄时的白平衡校正，颜色和原片一致（旧照片没有记录时按当前设置自动计算）
    private func redevelopSettings(_ record: CaptureRecord?) -> ProcessingSettings {
        var s = settings.processing
        if let g = record?.wbGains, g.count == 3 {
            s.wbFixed = SIMD3<Float>(g[0], g[1], g[2])
        }
        if let n = record?.wbNeutral, n.count == 2 {
            s.wbNeutral = SIMD2<Float>(n[0], n[1])
        }
        if record?.spotMetered == true { s.autoBrightness = false }
        s.captureOffset = record?.captureOffset ?? 0
        return s
    }

    func removeMissingAsset(id: String) {
        records.remove(id: id)
        recentAssetIDs = records.ids
    }

    /// 快速预览（小尺寸）
    func previewRedevelop(dng: Data, record: CaptureRecord?, style: FilmStyle, adjustments a: StyleAdjustments,
                          completion: @escaping @MainActor (CGImage?) -> Void) {
        let look = self.look(for: style, adjustments: a)
        let settings = redevelopSettings(record)
        let lens = LensKind(rawValue: record?.lens ?? "") ?? .wide
        let crop = record?.crop.map { CGFloat($0) } ?? lens.cropFactor
        let bias = record?.biasEV ?? 0
        let developer = self.developer
        developQueue.async {
            let res = try? developer.develop(dng: dng, look: look, biasEV: bias, crop: crop,
                                             settings: settings, scale: 0.35, encode: false)
            let image = res?.image
            Task { @MainActor in completion(image) }
        }
    }

    /// 导出新的 JPEG/HEIC（不影响原图）
    func exportRedevelop(dng: Data, record: CaptureRecord?, style: FilmStyle, adjustments a: StyleAdjustments,
                         completion: @escaping @MainActor (Bool) -> Void) {
        let look = self.look(for: style, adjustments: a)
        let settings = redevelopSettings(record)
        let lens = LensKind(rawValue: record?.lens ?? "") ?? .wide
        let crop = record?.crop.map { CGFloat($0) } ?? lens.cropFactor
        let bias = record?.biasEV ?? 0
        let developer = self.developer
        processingCount += 1
        developQueue.async {
            do {
                let res = try developer.develop(dng: dng, look: look, biasEV: bias, crop: crop,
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
