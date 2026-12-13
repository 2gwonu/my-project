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
    /// 这台手机有前置摄像头（翻转按钮）
    @Published var frontAvailable = false
    /// 正在用前置摄像头
    var isFront: Bool { currentLens == .front }
    /// 切到前置之前的倍率：翻回后置时恢复
    private var backZoom: CGFloat = 1
    /// 正在切向前置（失败时用来恢复倍率、给出专门的提示）
    private var flippingToFront = false
    /// 本次运行是否已经提示过“前置是 ProRAW”
    private var frontNoticeShown = false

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
    /// 上次换镜头耗时（毫秒）：相机重新配置完成、新镜头第一帧画面到达。设置页里显示，便于排查卡顿
    @Published var lastLensTiming: (config: Int, firstFrame: Int)?
    @Published var lastLensSteps: String?
    /// 上一张照片冲洗的耗时和参数（设置页显示，排查“有时很慢 / 很暗”）
    @Published var lastDevelopInfo: [(String, String)]?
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
    // 每份定格小图和它的测光参数成对更换。只复用同一份定格图上参数未变的结果。
    private struct SampleKey: Equatable {
        let styleID: String
        let adjustments: StyleAdjustments
        let native: Bool
        let skin: Bool
    }
    private weak var renderedSource: CIImage?
    private var renderedKeys: [String: SampleKey] = [:]
    private var sampleGeneration = 0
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
    /// 色卡校准模式（不保存，App 重启后是关的；每颗镜头拍够 chartTarget 张自动关）
    @Published var chartMode = false { didSet { if chartMode != oldValue { chartShots = 0 } } }
    @Published var chartShots = 0
    static let chartTarget = 3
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

    // MARK: 手动对焦 / 手动曝光
    /// 当前镜头的手动控制范围
    @Published private(set) var manualCaps: CameraController.ManualCapabilities?
    /// 手动对焦中
    @Published private(set) var manualFocusOn = false
    /// 手动对焦的镜头位置（0 = 最近 … 1 = 最远）
    @Published private(set) var focusPosition: Float = 0.5
    /// 手动 ISO / 快门（秒）；nil = 这一项自动
    @Published private(set) var manualISO: Float?
    @Published private(set) var manualShutter: Double?
    /// 手动曝光时相机测得的曝光偏差（EV）
    @Published private(set) var meterOffset: Float = 0
    var manualExposureActive: Bool { manualISO != nil || manualShutter != nil }
    /// 最近一帧的实际 ISO / 快门（切到手动时从这里开始，画面不跳）
    private(set) var liveISO: Float = 100
    private(set) var liveShutter: Double = 1.0 / 60
    /// 自动对焦当前的镜头位置
    private var liveLensPosition: Float = 0.5

    /// App 的自动亮度现在是否生效：点测光、手动曝光时以相机实际曝光为准
    private var metering: LiveMetering {
        LiveMetering(enabled: settings.autoBrightness, spot: spotMetering, manual: manualExposureActive)
    }
    var autoBrightnessActive: Bool { metering.automatic }
    var pipelineBias: Float { metering.pipelineBias(exposureBias) }

    // MARK: 定时自拍
    /// 倒计时剩余秒数（0 = 没有在倒计时）
    @Published private(set) var countdown = 0
    private var timerTask: Task<Void, Never>?

    // MARK: 微距
    /// 正在用超广角拍近处（用户点“微距”按钮打开）
    @Published private(set) var macroActive = false
    /// 主摄已经对不上焦（太近）：显示一个可以点开的微距按钮
    @Published private(set) var macroAvailable = false
    private var nearSince: TimeInterval?
    private var macroToastShown = false
    /// 手动面板开着（这时才让对焦滑杆跟着自动对焦刷新）
    var manualPanelOpen = false

    let location = LocationProvider()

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
    private let developQueue = DispatchQueue(label: "zs.develop", qos: .userInitiated, autoreleaseFrequency: .workItem)
    private let thumbnailRenderer = ThumbnailRenderer()
    private var applyingSelection = false
    private var cancellables = Set<AnyCancellable>()
    private var toastTask: Task<Void, Never>?
    private var started = false

    private let canWritePhotos: () -> Bool

    init(canWritePhotos: @escaping () -> Bool = { PhotoLibraryService.canWrite }) {
        self.canWritePhotos = canWritePhotos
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
        settings.$mirrorFront
            .removeDuplicates()
            .sink { cam.setMirrorFront($0) }
            .store(in: &cancellables)
        // 胶片宽容度预留：需要自动亮度把成片亮度补回来
        settings.$autoBrightness
            .removeDuplicates()
            .sink { cam.setCaptureReserve($0) }
            .store(in: &cancellables)
        // 亮处保护：需要自动亮度把成片亮度补回来，所以两个都打开才生效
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
        location.onDenied = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.settings.saveLocation else { return }
                self.settings.saveLocation = false
                self.showToast("没有定位权限，无法记录拍摄地点。可以在系统设置 → 隐私与安全性 → 定位服务中允许。")
            }
        }
        let loc = location
        settings.$saveLocation
            .removeDuplicates()
            .sink { loc.setEnabled($0) }
            .store(in: &cancellables)
        settings.$autoMacro
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] on in
                Task { @MainActor [weak self] in
                    guard let self, !on else { return }
                    self.macroAvailable = false
                    if self.macroActive { self.exitMacro() }
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - 计算属性

    /// 顶栏的格式标记，例如“RAW 12MP”“ProRAW 48MP”；2x 裁切按裁切后的像素算
    var captureBadge: String {
        let crop = Double(self.crop)
        let r = settings.aspect.rect(in: CGSize(width: 4, height: 3))
        let frac = Double(r.width * r.height / 12)
        let mp = max(1, Int((Double(rawPixels) * frac / (crop * crop) / 1_000_000).rounded()))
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
        PhotoLibraryService.requestAuthorization { _ in
            if !PhotoLibraryService.canWrite {
                Task { @MainActor [weak self] in
                    self?.showToast("没有相册写入权限，请在系统设置中允许添加照片。")
                }
            }
        }
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        sceneActive = phase == .active
        if !sceneActive { cancelSelfTimer() }
        guard started, self.phase == .ready || self.phase == .preparing else { return }
        switch phase {
        case .active: if !viewerOpen { camera.start() }
        case .background: camera.stop()
        default: break
        }
    }

    private func wireCamera() {
        camera.onReady = { [weak self] lenses, range, kind, hasFront in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lenses = lenses
                self.frontAvailable = hasFront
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
                let wasFlippingToFront = self.flippingToFront
                self.flippingToFront = false
                if ok, kind == .front, self.rawIsProRAW, !self.frontNoticeShown {
                    // 如实告诉用户：前置拍的是 ProRAW，不是零处理的单帧 Bayer RAW
                    self.frontNoticeShown = true
                    self.showToast("前置摄像头只能拍 ProRAW（系统限制）：已含苹果的多帧合成和降噪。冲洗时照样不锐化、不做局部色调映射。")
                }
                if !ok {
                    self.pendingLens = nil
                    if wasFlippingToFront {
                        // 前置拍不了 RAW：控制器已经给出专门的提示；倍率回到切换前
                        self.zoom = self.backZoom
                    } else {
                        self.macroActive = false
                        self.zoom = self.baseZoom(self.currentLens)
                        self.showToast("切换镜头失败")
                    }
                } else if let next = self.pendingLens {
                    self.pendingLens = nil
                    self.requestLens(next)
                }
                // 已经换到新镜头，但倍率比它的基础倍率还小（例如继续往广角缩），再换一次
                if ok, self.zoom < self.baseZoom(self.currentLens) - 0.001 {
                    self.requestLens(self.bestLens(for: self.zoom))
                }
                self.pushPreviewState()
                // 没有接着换下一颗镜头时，告诉取景框新画面可以接上了
                if !ok && !self.lensSwitching {
                    self.previewMailbox.send(.cancel)
                } else if !self.lensSwitching {
                    self.previewMailbox.send(.settle(expectedCrop: self.crop))
                }
            }
        }
        camera.onLensSteps = { [weak self] steps in
            Task { @MainActor [weak self] in
                self?.lastLensSteps = steps
            }
        }
        camera.onLensTiming = { [weak self] config, frame in
            Task { @MainActor [weak self] in
                self?.lastLensTiming = (config, frame)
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
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.readout.update(iso: iso, time: time, aperture: aperture)
                self.liveISO = iso
                self.liveShutter = Double(time)
            }
        }
        camera.onManualCapabilities = { [weak self] caps in
            Task { @MainActor [weak self] in self?.applyCapabilities(caps) }
        }
        camera.onManualFocusReset = { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.manualFocusOn else { return }
                self.manualFocusOn = false
                self.pushPreviewState()
            }
        }
        camera.onMeterOffset = { [weak self] off in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let v = (off * 10).rounded() / 10
                if v != self.meterOffset { self.meterOffset = v }
            }
        }
        camera.onFocusState = { [weak self] position, adjusting in
            Task { @MainActor [weak self] in self?.focusStateChanged(position: position, adjusting: adjusting) }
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
                       filmProfile: LookParameters.profile(style, a, native: settings.nativeFilm),
                       grain: a.grain,
                       grainSize: a.grainSize,
                       halation: a.halation,
                       bloom: max(a.bloom, 0),
                       vignette: a.vignette,
                       exposureEV: a.exposure,
                       contrast: a.contrast,
                       saturation: a.saturation,
                       temperature: a.temperature,
                       skinDeYellow: settings.skinDeYellow ? 1 : 0)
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
            lens: currentLens.physical,
            look: look(for: selectedStyle, adjustments: adjustments),
            biasEV: pipelineBias,
            crop: crop,
            aspect: settings.aspect,
            autoBrightness: autoBrightnessActive,
            protectBrightAreas: settings.highlightProtect && settings.autoBrightness,
            wbStrength: Float(settings.wbStrength),
            wbFixed: wbFixed,
            grainEnabled: settings.previewGrain,
            calibration: settings.previewCalibration ? calibrationStore.curve(for: currentLens.calibrationKey) : nil,
            exposureOffsets: settings.previewCalibration ? calibrationStore.exposureTable(for: currentLens.calibrationKey) : nil,
            showHistogram: settings.showHistogram,
            wantsThumbnails: thumbnailsWanted,
            paused: previewPaused,
            measureHighlights: settings.highlightProtect && autoBrightnessActive,
            zebra: settings.zebra,
            peaking: manualFocusOn && settings.focusPeaking,
            sensorColor: DNGColorInfo.stored(lens: currentLens.calibrationKey)
        )
        camera.preview.update(state)
    }

    // MARK: - 风格抽屉的样张

    func setDrawerOpen(_ open: Bool) {
        drawerOpen = open
        if open {
            refreshStyleSamples(newSnapshot: true)
        } else {
            sampleGeneration &+= 1
            thumbnailsWanted = false
            viewfinderSample = nil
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
        let sameSource = renderedSource === source.image
        var keys: [String: SampleKey] = [:]
        var jobs: [ThumbnailRenderer.Job] = []
        var reused: [String: CGImage] = [:]
        func enqueue(_ key: String, _ style: FilmStyle, _ a: StyleAdjustments,
                     _ image: CIImage, _ frame: FrameParameters, _ previous: CGImage?) {
            let signature = SampleKey(styleID: style.id, adjustments: a, native: settings.nativeFilm,
                                      skin: settings.skinDeYellow)
            keys[key] = signature
            if sameSource, renderedKeys[key] == signature, let previous {
                reused[key] = previous
            } else {
                jobs.append(ThumbnailRenderer.Job(key: key, source: image, frame: frame,
                                                  look: look(for: style, adjustments: a)))
            }
        }
        for style in styles {
            enqueue(style.id, style, adjustmentStore.adjustments(for: style),
                    source.image, source.frame, styleThumbnails[style.id])
        }
        if mode == .reference, let ref = referenceSample {
            var withGrain = ref.frame
            withGrain.grainEnabled = true
            enqueue("big:selected", selectedStyle, adjustments, ref.large, withGrain, referenceLarge)
            enqueue("big:original", .original, FilmStyleDefaults.original, ref.large, ref.frame, referenceOriginalLarge)
        }
        sampleGeneration &+= 1
        let generation = sampleGeneration
        guard !jobs.isEmpty else { return }
        thumbnailRenderer.render(jobs) { [weak self, keys, reused, image = source.image] result in
            Task { @MainActor [weak self] in
                guard let self, self.drawerOpen, self.sampleMode == mode,
                      self.sampleGeneration == generation else { return }
                self.renderedSource = image
                self.renderedKeys = keys
                var thumbs = reused.merging(result) { _, fresh in fresh }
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
        guard !isFront, !flippingToFront else { return }    // 前置只有一颗镜头，不变焦
        let clamped = min(max(z, minZoom), maxZoom)
        guard abs(clamped - zoom) > 0.0005 || !interactive else { return }
        // 用户自己变焦：退出微距（下面会换回这个倍率最合适的镜头）
        if macroActive { macroActive = false }
        let from = displayedZoom
        zoom = clamped
        let best = bestLens(for: clamped)
        if lensSwitching && !interactive {
            // 即使点回当前镜头，也要覆盖尚未完成的切换请求。
            pendingLens = best
        } else if clamped < baseZoom(currentLens) - 0.001 || (!interactive && best != currentLens) {
            requestLens(best, from: from)
        } else if !interactive && !lensSwitching && abs(displayedZoom - from) > 0.01 {
            // 同一颗镜头换倍率（例如 1× → 2×）：取景画面平滑缩放过去，不再一下跳过去
            previewMailbox.send(.begin(fromZoom: from, toZoom: displayedZoom, waitsForLens: false))
            pushPreviewState()
            previewMailbox.send(.settle(expectedCrop: crop))
            return
        }
        pushPreviewState()
    }

    /// 取景框现在看到的视角（等效倍率）：当前镜头的基础倍率和裁切后倍率取大
    private var displayedZoom: CGFloat { max(zoom, baseZoom(currentLens)) }

    private var previewMailbox: FrameMailbox { camera.preview.mailbox }

    /// 双指缩放结束：换到最合适的镜头
    func endZoomGesture() {
        guard !isFront else { return }
        let best = bestLens(for: zoom)
        if lensSwitching && !flippingToFront { pendingLens = best }
        else if !flippingToFront && best != currentLens { requestLens(best) }
    }

    private func requestLens(_ kind: LensKind, from: CGFloat? = nil) {
        let target = kind.physical
        if lensSwitching {
            pendingLens = target
            previewMailbox.send(.begin(fromZoom: from ?? displayedZoom, toZoom: max(zoom, baseZoom(target)),
                                       waitsForLens: true))
            return
        }
        guard target != currentLens else { return }
        lensSwitching = true
        // 取景框：定格当前画面、平滑缩放到新镜头的视角，新镜头出画面后淡入（见 PreviewRenderer）
        previewMailbox.send(.begin(fromZoom: from ?? displayedZoom, toZoom: max(zoom, baseZoom(target)),
                                   waitsForLens: true))
        camera.select(lens: target)
    }

    /// 前后摄像头翻转。前置不变焦（倍率 1），翻回后置时回到之前的倍率和镜头。
    /// 取景框：定格当前画面，新摄像头出画面后淡入（不做缩放动画）
    func flipCamera() {
        guard frontAvailable, phase == .ready, !lensSwitching else { return }
        if macroActive { macroActive = false }
        if isFront {
            zoom = backZoom
            let target = bestLens(for: zoom)
            requestLens(target, from: max(zoom, baseZoom(target)))
        } else {
            backZoom = zoom
            zoom = 1
            flippingToFront = true
            requestLens(.front, from: 1)
        }
        pushPreviewState()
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
        // 竖屏：设备坐标（传感器横屏方向）= (y, 1 - x)；前置镜像时画面左右翻过，= (y, x)
        if isFront && settings.mirrorFront {
            camera.focus(at: CGPoint(x: y, y: x), meter: meter)
        } else {
            camera.focus(at: CGPoint(x: y, y: 1 - x), meter: meter)
        }
    }

    func resetMetering() {
        camera.resetMetering()
    }

    // MARK: - 拍摄

    /// 快门现在能不能按
    @Published private var sceneActive = true

    var canShoot: Bool {
        sceneActive && !viewerOpen && !previewPaused && phase == .ready && !lensSwitching && shutterReady &&
        interruption == nil && CapturePolicy.hasCapacity(pending: processingCount,
            highResolution: rawPixels >= 40_000_000 || settings.proRAW48)
    }

    private func checkPhotoAccess() -> Bool {
        guard canWritePhotos() else {
            showToast("无法保存照片，请在系统设置中允许添加照片。")
            return false
        }
        return true
    }

    /// 按快门（屏幕快门键、音量键）：有定时就开始倒计时，倒计时中再按一次 = 取消
    func shutterPressed() {
        if countdown > 0 {
            cancelSelfTimer()
            return
        }
        guard canShoot, checkPhotoAccess() else { return }
        let seconds = settings.selfTimer
        guard seconds > 0 else {
            guard steadyTask == nil else { return }       // 等手稳的这一小会儿里再按，不重复拍
            ShakeMeter.quietUntil = CACurrentMediaTime() + 0.8
            steadyTask = Task { @MainActor [weak self] in
                await self?.waitUntilSteady()
                guard !Task.isCancelled else { return }
                self?.steadyTask = nil
                self?.shutter()
            }
            return
        }
        countdown = seconds
        timerTask = Task { @MainActor [weak self] in
            for remaining in stride(from: seconds, to: 0, by: -1) {
                guard let self, !Task.isCancelled else { return }
                self.countdown = remaining
                UISelectionFeedbackGenerator().selectionChanged()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            guard let self, !Task.isCancelled else { return }
            // 时间到时如果正在换镜头 / 上一张还在占用，最多再等 2 秒
            var waited = 0
            while !self.canShoot && waited < 20 && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 100_000_000)
                waited += 1
            }
            guard !Task.isCancelled else { return }
            self.countdown = 0
            // 定时自拍就是为了不碰手机：时间到时不再震动（震动会把照片震糊）
            ShakeMeter.quietUntil = CACurrentMediaTime() + 0.8
            self.shutter()
        }
    }

    /// 稳了再拍：按快门时手指会把手机按得一晃（约 0.1 秒）。陀螺仪显示现在曝光会糊时，最多等 0.35 秒，稳下来立刻拍；
    /// 等不到也照样拍。“会糊”按晃动造成的模糊超过 1.5 个像素算：
    ///   模糊（像素）= 角速度 × 快门时间 × 焦距（像素）÷ 光学防抖的减抖倍数
    /// 焦距（像素）= 4032 × 等效焦距 ÷ 36 mm（iPhone 15 Pro：超广角 13 mm、主摄 24 mm、2x 48 mm、3x 长焦 77 mm）。
    /// 光学防抖按 4 倍（2 档）算，比苹果宣称的保守；超广角没有光学防抖，按 1 倍。
    func waitUntilSteady() async {
        let mm: Double, ois: Double
        switch currentLens {
        case .ultraWide: mm = 13; ois = 1
        case .wide: mm = 24; ois = 4
        case .wide2x: mm = 48; ois = 4
        case .tele: mm = 77; ois = 4
        case .front: return
        }
        let t = manualShutter ?? liveShutter
        let focalPx = 4032 * mm / 36
        let limit = 1.5 * ois / (focalPx * max(t, 1.0 / 8000))
        let start = CACurrentMediaTime()
        while !Task.isCancelled, ShakeMeter.fresh, ShakeMeter.rate > limit, CACurrentMediaTime() - start < 0.35 {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    private var steadyTask: Task<Void, Never>?

    func cancelSelfTimer() {
        steadyTask?.cancel()
        steadyTask = nil
        timerTask?.cancel()
        timerTask = nil
        countdown = 0
    }

    func shutter() {
        guard canShoot, checkPhotoAccess() else { return }
        let style = selectedStyle
        var processing = settings.processing
        processing.wbFixed = wbFixed
        // 点按测光 / 手动曝光时以相机的实际曝光为准，成片不再做自动亮度（和取景框一致）
        if !autoBrightnessActive { processing.autoBrightness = false }
        processing.captureOffset = min(highlightBias, 0)
        processing.mirror = isFront && settings.mirrorFront
        let context = CaptureContext(
            look: look(for: style, adjustments: adjustments),
            styleID: style.id,
            styleName: style.name,
            biasEV: pipelineBias,
            lens: currentLens,
            crop: crop,
            previewStats: (chartMode || settings.previewCalibration) ? camera.preview.currentStats : nil,
            exposureKey: camera.preview.currentExposureKey,
            settings: processing,
            isMonochrome: style.isMonochrome || style.category == .blackWhite,
            location: settings.saveLocation ? location.currentLocation : nil,
            chartCalibration: chartMode, manualMetering: spotMetering || manualExposureActive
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
            let receivedAt = CACurrentMediaTime()
            developQueue.async {
                do {
                    let waitMS = Int(((CACurrentMediaTime() - receivedAt) * 1000).rounded())
                    // 记下这颗镜头的颜色矩阵，取景框用同样的“快过曝”判断（第一次拍之前取景框按旧方式判断）
                    if let info = DNGColorInfo(data: raw.dng) {
                        let key = ctx.lens.calibrationKey
                        if DNGColorInfo.stored(lens: key) != info {
                            DNGColorInfo.store(info, lens: key)
                            Task { @MainActor [weak self] in self?.pushPreviewState() }
                        }
                    }
                    let res = try developer.develop(dng: raw.dng, look: ctx.look, biasEV: ctx.biasEV,
                                                    crop: ctx.crop, settings: ctx.settings, collectStats: ctx.previewStats != nil)
                    guard let encoded = res.encoded else { throw DevelopError.encodeFailed }
                    let thumb = res.thumbnail
                    let stats = res.stats
                    let wb = res.wbGains
                    let neutral = res.wbNeutral
                    let totalBytes = encoded.count + (ctx.settings.saveDNG ? raw.dng.count : 0)
                    Task { @MainActor [weak self] in self?.settings.recordPhotoSize(bytes: totalBytes) }
                    let report = res.report
                    let stabilization = raw.lensStabilization
                    let saveStart = CACurrentMediaTime()
                    PhotoLibraryService.save(encoded: encoded, uti: res.uti,
                                             dng: ctx.settings.saveDNG ? raw.dng : nil,
                                             location: ctx.location, capturedAt: ctx.capturedAt) { saveResult in
                        let saveMS = Int(((CACurrentMediaTime() - saveStart) * 1000).rounded())
                        Task { @MainActor [weak self] in
                            self?.lastDevelopInfo = Self.describe(report, waitMS: waitMS, saveMS: saveMS,
                                                                  lensStabilization: stabilization)
                        }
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

    /// 冲洗报告 → 设置页的几行文字
    nonisolated static func describe(_ r: DevelopReport, waitMS: Int, saveMS: Int,
                                     lensStabilization: String) -> [(String, String)] {
        let total = waitMS + r.statsMS + r.decodeMS + r.renderMS + r.extraMS + r.encodeMS + saveMS
        var rows: [(String, String)] = [
            ("合计", "\(total) 毫秒"),
            ("排队等前一张", "\(waitMS) 毫秒"),
            ("自动亮度 / 白平衡（小图）", "\(r.statsMS) 毫秒"),
            ("RAW 解码", "\(r.decodeMS) 毫秒" + (r.headroom ? "（两份）" : "")),
            ("处理 + 渲染", "\(r.renderMS) 毫秒"),
            ("统计 + 缩略图", "\(r.extraMS) 毫秒"),
            ("编码", "\(r.encodeMS) 毫秒"),
            ("存入相册", "\(saveMS) 毫秒"),
        ]
        var shot = ""
        if let iso = r.iso { shot += "ISO \(Int(iso.rounded()))" }
        if let t = r.shutter { shot += t >= 0.5 ? "  \(String(format: "%.1f", t)) 秒" : "  1/\(Int((1 / t).rounded())) 秒" }
        if let e = r.ev100 { shot += "  EV100 \(String(format: "%.1f", e))" }
        if !shot.isEmpty { rows.append(("拍摄参数", shot)) }
        rows.append(("光学防抖", lensStabilization))
        rows.append(("冲洗提亮", String(format: "%+.2f 档", r.autoEV)))
        if r.chromaSigma > 0 { rows.append(("去彩色噪点半径", String(format: "%.1f 像素", r.chromaSigma))) }
        return rows
    }

    private func finishCapture(saveResult: Result<SavedAsset, Error>, thumbnail: CGImage?,
                               stats: ImageStats?, wbGains: SIMD3<Float>, wbNeutral: SIMD2<Float>?,
                               context: CaptureContext) {
        processingCount = max(0, processingCount - 1)

        switch saveResult {
        case .success(let saved):
            let wantedDNG = context.settings.saveDNG
            records.add(id: saved.id, record: CaptureRecord(biasEV: context.biasEV, lens: context.lens.rawValue,
                                                            crop: Double(context.crop),
                                                            styleName: context.styleName,
                                                            hasDNG: wantedDNG && !saved.dngFailed, date: context.capturedAt,
                                                            dngAssetID: saved.dngAssetID,
                                                            wbGains: [wbGains.x, wbGains.y, wbGains.z],
                                                            wbNeutral: wbNeutral.map { [$0.x, $0.y] },
                                                            autoBrightness: context.settings.autoBrightness,
                                                            cameraMetered: context.settings.cameraMetered,
                                                            protectBrightAreas: context.settings.protectBrightAreas,
                                                            captureOffset: context.settings.captureOffset,
                                                            aspect: context.settings.aspect.rawValue,
                                                            mirrored: context.settings.mirror ? true : nil))
            recentAssetIDs = records.ids
            if recentAssetIDs.first == saved.id, let thumbnail {
                lastThumbnail = UIImage(cgImage: thumbnail)
            }
            if wantedDNG && saved.dngFailed {
                showToast("照片已保存，但 DNG 原片没能保存：\(saved.pairError ?? "未知错误")")
            } else if records.storageError != nil {
                showToast("照片已存入相册，但拍摄参数未能写入本机。")
            } else if saved.dngSeparate {
                showToast("DNG 无法和照片合并，已单独存为一张：\(saved.pairError ?? "")")
            }
        case .failure(let error):
            showToast(error.localizedDescription)
        }

        // 自动校准：比较拍照那一刻的取景帧和成片
        if context.chartCalibration {
            // 色卡校准：只学颜色。色卡的亮度分布和真实照片完全不同，拿它学亮度曲线会把曲线带歪
            // （模拟：只拍色卡、亮度曲线照学时，有的颜色反而比不校正差 3；不学亮度曲线时最多差 0.16）
            if context.isMonochrome {
                showToast("黑白风格下不能做色卡校准，请先换成彩色风格")
            } else if let preview = context.previewStats, let final = stats,
                      calibrationStore.updateColorOnly(lensKey: context.lens.calibrationKey, preview: preview, final: final) {
                calibrationSamples = calibrationStore.totalSamples
                pushPreviewState()
                if chartMode {
                    chartShots += 1
                    if chartShots >= Self.chartTarget {
                        chartMode = false
                        showToast("色卡校准完成（这颗镜头）。换其他镜头可以再开一次")
                    } else {
                        showToast("色卡校准：已拍 \(chartShots)/\(Self.chartTarget) 张，稍微换个角度再拍")
                    }
                }
            } else {
                showToast("这张没认出色卡（太糊、太暗或过曝），没有用来校准，再拍一张")
            }
        } else if settings.previewCalibration, context.settings.cameraMetered, let preview = context.previewStats, let final = stats {
            let lensKey = context.lens.calibrationKey
            // 先看曝光差：暗处取景视频被系统额外提亮时，差的是曝光，记进按光线分档的曝光修正表，
            // 不进校准曲线（否则会把正常光线下的取景也带暗）
            var exposureMismatch = false
            // 点按测光的照片不参与（那时取景框和成片的亮度都由相机测光决定，不是这里要修的问题）
            if let key = context.exposureKey,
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
        if let record { s.autoBrightness = record.effectiveBrightness(fallback: s.autoBrightness) }
        s.cameraMetered = record?.cameraMetered ?? false
        s.protectBrightAreas = record?.protectBrightAreas ?? s.protectBrightAreas
        s.captureOffset = record?.captureOffset ?? 0
        s.aspect = record?.aspect.flatMap(FrameAspect.init(rawValue:)) ?? .r4x3
        s.mirror = record?.mirrored ?? false
        return s
    }

    func removeMissingAsset(id: String) {
        records.remove(id: id)
        recentAssetIDs = records.ids
    }

    /// 快速预览（小尺寸）
    func previewRedevelop(source: RAWDeveloper.PreviewSource, record: CaptureRecord?, style: FilmStyle, adjustments a: StyleAdjustments,
                          completion: @escaping @MainActor (CGImage?) -> Void) {
        let look = self.look(for: style, adjustments: a)
        let settings = redevelopSettings(record)
        let lens = LensKind(rawValue: record?.lens ?? "") ?? .wide
        let crop = record?.crop.map { CGFloat($0) } ?? lens.cropFactor
        let bias = record?.biasEV ?? 0
        let developer = self.developer
        developQueue.async {
            let image = try? developer.preview(source: source, look: look, biasEV: bias,
                                               crop: crop, settings: settings)
            Task { @MainActor in completion(image) }
        }
    }

    /// 导出新的 JPEG/HEIC（不影响原图）
    func exportRedevelop(dng: Data, record: CaptureRecord?, style: FilmStyle, adjustments a: StyleAdjustments,
                         completion: @escaping @MainActor (Bool) -> Void) {
        guard checkPhotoAccess() else { completion(false); return }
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
                                                settings: settings, collectStats: false)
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
                            self.showToast(self.records.storageError == nil
                                ? "已导出新照片（\(style.name)）" : "照片已导出，但拍摄记录保存失败。")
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

    // MARK: - 手动对焦 / 手动曝光

    private func applyCapabilities(_ caps: CameraController.ManualCapabilities) {
        manualCaps = caps
        // 手动 ISO / 快门按新镜头的范围限幅（相机那边已经限幅，这里让界面显示一致）
        if let i = manualISO { manualISO = min(max(i, caps.minISO), caps.maxISO) }
        if let t = manualShutter { manualShutter = min(max(t, caps.minShutter), caps.maxShutter) }
    }

    /// 打开 / 关闭手动对焦。打开时从自动对焦当前的位置开始，画面不跳
    func setManualFocusEnabled(_ on: Bool) {
        guard on != manualFocusOn else { return }
        if on {
            guard manualCaps?.manualFocus ?? true else {
                showToast("这颗镜头不支持手动对焦")
                return
            }
            focusPosition = liveLensPosition
            camera.setManualFocus(focusPosition)
        } else {
            camera.setManualFocus(nil)
        }
        manualFocusOn = on
        pushPreviewState()
    }

    func setFocusPosition(_ p: Float) {
        focusPosition = min(max(p, 0), 1)
        if !manualFocusOn {
            manualFocusOn = true
            pushPreviewState()
        }
        camera.setManualFocus(focusPosition)
    }

    /// iso：nil = 自动
    func setManualISO(_ iso: Float?) {
        manualISO = iso
        applyManualExposure()
    }

    /// shutter（秒）：nil = 自动
    func setManualShutter(_ t: Double?) {
        manualShutter = t
        applyManualExposure()
    }

    /// 对焦、ISO、快门全部回到自动
    func resetManual() {
        manualISO = nil
        manualShutter = nil
        applyManualExposure()
        setManualFocusEnabled(false)
    }

    private func applyManualExposure() {
        if !manualExposureActive { meterOffset = 0 }
        camera.setManualExposure(iso: manualISO, shutter: manualShutter)
        pushPreviewState()
    }

    /// 可选的 ISO 档位（1/3 档）
    var isoStops: [Float] {
        let all: [Float] = [25, 32, 40, 50, 64, 80, 100, 125, 160, 200, 250, 320, 400, 500, 640, 800, 1000,
                            1250, 1600, 2000, 2500, 3200, 4000, 5000, 6400, 8000, 10000, 12800]
        guard let c = manualCaps else { return all.filter { $0 >= 50 && $0 <= 3200 } }
        var v = all.filter { $0 >= c.minISO * 0.999 && $0 <= c.maxISO * 1.001 }
        if v.first.map({ $0 > c.minISO * 1.12 }) ?? true { v.insert(c.minISO.rounded(), at: 0) }
        if v.last.map({ $0 < c.maxISO / 1.12 }) ?? true { v.append(c.maxISO.rounded()) }
        return v
    }

    /// 可选的快门档位（1/3 档，秒）
    var shutterStops: [Double] {
        let denominators: [Double] = [8000, 6400, 5000, 4000, 3200, 2500, 2000, 1600, 1250, 1000, 800, 640, 500, 400,
                                      320, 250, 200, 160, 125, 100, 80, 60, 50, 40, 30, 25, 20, 15, 13, 10, 8, 6, 5,
                                      4, 3, 2.5, 2, 1.6, 1.3, 1]
        let all = denominators.map { 1 / $0 }
        guard let c = manualCaps else { return all.filter { $0 <= 1.0 / 4 } }
        return all.filter { $0 >= c.minShutter * 0.98 && $0 <= c.maxShutter * 1.02 }
    }

    static func shutterText(_ t: Double) -> String {
        if t >= 0.5 { return String(format: "%.1f″", t) }
        let d = 1 / t
        return d >= 10 ? "1/\(Int(d.rounded()))" : "1/" + String(format: "%g", (d * 10).rounded() / 10)
    }

    // MARK: - 微距（太近时提示，用户点按钮才换超广角）
    //
    // 不再自动切换：镜头位置（lensPosition）只说明“对焦马达在行程的哪里”，每台手机、每颗镜头的标定不同，
    // 用它估算距离来决定“什么时候换回主摄”并不可靠——实测会卡在超广角上换不回来、或来回切换。
    // 现在只做一件可靠的事：主摄对焦马达停在最近端（文档：0 = 能对焦的最近距离）一段时间，就在右上角
    // 显示白色“微距”按钮提示；点了才换，再点（或点镜头按钮 / 变焦）就换回。

    private func focusStateChanged(position p: Float, adjusting: Bool) {
        liveLensPosition = p
        // 手动面板开着、自动对焦时，对焦滑杆跟着实际位置走（切到手动时不跳）。面板没开就不刷新界面
        if manualPanelOpen && !manualFocusOn && abs(p - focusPosition) > 0.02 { focusPosition = p }
        guard settings.autoMacro, !macroActive, !manualFocusOn, phase == .ready, !lensSwitching,
              currentLens == .wide, zoom < 1.5,
              lenses.contains(where: { $0.kind == .ultraWide }) else {
            nearSince = nil
            if macroAvailable && !macroActive { macroAvailable = false }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if p <= 0.03 {
            if nearSince == nil { nearSince = now }
            if now - (nearSince ?? now) >= 0.8, !macroAvailable { macroAvailable = true }
        } else if p > 0.08 {
            // 留一点滞后，免得按钮闪
            nearSince = nil
            if macroAvailable { macroAvailable = false }
        }
    }

    /// 进入微距：换到超广角，倍率不变（中心裁切保持同样的取景）
    func enterMacro() {
        guard !macroActive, lenses.contains(where: { $0.kind == .ultraWide }) else { return }
        macroActive = true
        macroAvailable = false
        nearSince = nil
        requestLens(.ultraWide)
        if !macroToastShown {
            macroToastShown = true
            showToast("微距：用超广角近拍（中心裁切，约 300 万像素）。拍完点黄色“微距”按钮换回主摄")
        }
    }

    /// 退出微距，换回这个倍率最合适的镜头
    func exitMacro() {
        guard macroActive else { return }
        macroActive = false
        nearSince = nil
        requestLens(bestLens(for: zoom))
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
