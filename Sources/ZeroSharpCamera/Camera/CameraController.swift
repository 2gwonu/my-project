import AVFoundation
import CoreImage
import Foundation
import ImageIO
import QuartzCore

/// 相机会话：镜头探测、格式选择、关闭系统 HDR / 局部色调映射 / 防抖、Bayer RAW 拍摄、对焦测光。
/// 所有 AVCaptureSession 操作都在 sessionQueue 上串行执行。
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate,
                              AVCapturePhotoOutputReadinessCoordinatorDelegate {
    let session = AVCaptureSession()
    let preview: PreviewProcessor

    private let sessionQueue = DispatchQueue(label: "zs.camera.session")
    private let videoQueue = DispatchQueue(label: "zs.camera.video", qos: .userInteractive)
    private let photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()

    private var deviceInput: AVCaptureDeviceInput?
    private var devices: [LensKind: AVCaptureDevice] = [:]
    private var chosenFormats: [String: AVCaptureDevice.Format] = [:]
    private var rawFormat: OSType?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var inFlight: [Int64: PhotoCaptureDelegate] = [:]
    private var currentBias: Float = 0
    private var isConfigured = false
    private var activeLens: LensKind = .wide
    /// 设置里打开了“主摄 4800 万 ProRAW”
    private var proRAWPreferred = false
    /// 当前实际使用的是 ProRAW（主摄 4800 万，或者没有 Bayer RAW 的前置摄像头）
    private var proRAWActive = false
    /// 已确认能拍 Bayer RAW 的前置摄像头（uniqueID）。只在 sessionQueue 访问
    private var frontBayerConfirmed: Set<String> = []
    /// 当前是主摄 4800 万 ProRAW（拍摄优先级的特殊处理只针对它）
    private var proRAW48Active = false
    /// 前置摄像头：取景框和照片都镜像（像照镜子）。只在 sessionQueue 访问
    private var mirrorFront = true
    /// ProRAW 先用“最少处理”优先级（.speed）拍：系统多帧合成最少。
    /// 如果这台手机在 .speed 下只给 1200 万，就记住，之后改用系统要求的最高画质优先级。
    private var proRAWNeedsQuality = UserDefaults.standard.bool(forKey: "proRAW48NeedsQuality")
    /// 白平衡（只在 sessionQueue 访问）
    private var deviceWB: DeviceWhiteBalance = .auto
    /// “锁定”时记下的色温/色调：换镜头时用它，让新镜头保持同样的白平衡
    private var lockedTT: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?
    /// 自动白平衡换镜头交接：旧镜头最后的色温/色调，新镜头从这里起步（见 applyWhiteBalance）
    private var wbHandoff: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?
    /// 用户希望会话在运行（用于会话出错后按苹果 AVCam 的做法自动重启）
    private var wantsRunning = false
    private var notificationObservers: [NSObjectProtocol] = []
    /// 跟着当前镜头的 KVO（白平衡增益、系统压力），换镜头时重建
    private var deviceObservations: [NSKeyValueObservation] = []
    private var pressureLevel: AVCaptureDevice.SystemPressureState.Level = .nominal
    private let wbReportLock = NSLock()
    /// 换镜头计时（sessionQueue 写、videoQueue 读，用锁保护）
    private let switchTimingLock = NSLock()
    private var switchStartedAt: CFTimeInterval?
    private var switchConfigMS = 0
    private weak var switchTarget: AVCaptureDevice?
    /// 换镜头分步计时（只在 sessionQueue 上访问）
    private var switchStepStart: CFTimeInterval?
    private var switchSteps: [String] = []
    /// 高光优先测光（只在 sessionQueue 访问）
    private let highlightGuard = HighlightGuard()
    private var highlightProtect = false
    /// 是否允许自动曝光控制留出高光与胶片余量
    private var exposureProtectionEnabled = false
    /// 点按测光中（高光保护暂停）
    private var meteringMode: CameraMetering.Mode = .continuous
    private var spotActive: Bool { meteringMode == .spot }
    private var meteringGeneration = 0
    private var pendingBias: Float?
    private var biasCommand = 0
    private var firstBiasedFrame: Double?
    private var manualCommand = 0
    private var manualPending = false
    private var firstManualFrame: Double?
    /// 负片 / 黑白负片希望留出的设备曝光余量（EV，≥ 0）
    private var filmHeadroom: Float = 0
    /// 上一次实际加到设备上的额外补偿（高光保护 + 宽容度预留）
    private var metering: CameraMetering?
    private var appliedExtra: Float { metering?.reserve ?? 0 }
    private var wbGeneration = 0
    private var lastReportedKelvin: Float = -1000
    /// 手动对焦的镜头位置（0 = 最近 … 1 = 最远）；nil = 自动对焦。换镜头时回到自动（每颗镜头的位置含义不同）
    private var manualFocus: Float?
    /// 手动 ISO / 快门（秒）；都为 nil = 自动曝光。只设一个 = 另一个由 App 按相机测光自动跟随（快门优先 / ISO 优先）
    private var manualISO: Float?
    private var manualShutter: Double?
    private var manualExposureActive: Bool { manualISO != nil || manualShutter != nil }
    private var lastMeterTick: TimeInterval = 0
    /// 快门就绪状态（iOS 17 的 AVCapturePhotoOutputReadinessCoordinator，苹果推荐的快门按钮管理方式）
    private lazy var readiness: AVCapturePhotoOutputReadinessCoordinator = {
        let c = AVCapturePhotoOutputReadinessCoordinator(photoOutput: photoOutput)
        c.delegate = self
        return c
    }()

    /// 镜头列表、曝光补偿范围、起始镜头、有没有前置摄像头
    var onReady: (@Sendable ([LensOption], ClosedRange<Float>, LensKind, Bool) -> Void)?
    var onLensChanged: (@Sendable (LensKind, Bool, ClosedRange<Float>) -> Void)?
    /// 换镜头耗时（毫秒）：相机重新配置用时、从点按到新镜头第一帧画面的用时
    var onLensTiming: (@Sendable (Int, Int) -> Void)?
    /// 换镜头各步骤（文字，毫秒从点按算起），设置页显示
    var onLensSteps: (@Sendable (String) -> Void)?
    var onError: (@Sendable (String) -> Void)?
    var onShutter: (@Sendable () -> Void)?
    var onRAW: (@Sendable (Result<CapturedRAW, Error>) -> Void)?
    /// 当前拍摄格式：(是否 ProRAW, 照片像素数)
    var onCaptureInfo: (@Sendable (Bool, Int) -> Void)?
    /// 需要告诉用户的提示
    var onNotice: (@Sendable (String) -> Void)?
    /// 相机当前的白平衡（色温 K、色调），约每半秒一次
    var onWhiteBalanceInfo: (@Sendable (Float, Float) -> Void)?
    /// 会话被打断（来电、其他 App 占用相机、过热）时的说明；nil = 恢复
    var onInterruption: (@Sendable (String?) -> Void)?
    /// 快门是否可以按
    var onShutterReady: (@Sendable (Bool) -> Void)?
    /// 高光保护当前压暗了多少（EV，≤ 0）
    var onHighlightBias: (@Sendable (Float) -> Void)?
    /// 点按测光开始（true）/ 回到自动测光（false）
    var onExposureLock: (@Sendable (Bool) -> Void)?
    var onSpotMetering: (@Sendable (Bool) -> Void)?
    /// 实时曝光读数（ISO、快门秒数、光圈），约 4 次/秒
    var onExposureReadout: (@Sendable (Float, Float, Float) -> Void)?
    /// 当前镜头的手动控制范围（换镜头后通知）
    var onManualCapabilities: (@Sendable (ManualCapabilities) -> Void)?
    /// 对焦状态（约 5 次/秒）：镜头位置（0 最近…1 最远）、是否正在对焦。手动对焦滑杆和微距判断用
    var onFocusState: (@Sendable (Float, Bool) -> Void)?
    /// 手动曝光时相机测得的曝光偏差（EV，+ = 比相机认为的正常曝光亮）
    var onMeterOffset: (@Sendable (Float) -> Void)?
    /// 换镜头时手动对焦被取消（每颗镜头的对焦位置含义不同）
    var onManualFocusReset: (@Sendable () -> Void)?

    struct ManualCapabilities: Sendable {
        var minISO: Float
        var maxISO: Float
        /// 快门范围（秒）
        var minShutter: Double
        var maxShutter: Double
        var manualFocus: Bool
        var customExposure: Bool
        /// 每颗物理镜头的最近对焦距离（毫米；系统不提供时没有这一项）
        var minFocusMM: [LensKind: Float]
    }
    private var lastReadout: TimeInterval = 0    // 只在视频队列上用

    init(preview: PreviewProcessor) {
        self.preview = preview
        super.init()
        preview.onHighlightMeasurement = { [weak self] m, meter, sample in
            guard let self else { return }
            self.sessionQueue.async {
                guard self.metering == meter, self.pendingBias == nil,
                      sample.follows(self.firstBiasedFrame),
                      let device = self.deviceInput?.device,
                      sample.matches(iso: device.iso, seconds: CMTimeGetSeconds(device.exposureDuration))
                else { return }
                self.handleHighlight(m)
            }
        }
    }

    // MARK: - 高光优先测光

    func setHighlightProtection(_ on: Bool) {
        sessionQueue.async { [self] in
            guard highlightProtect != on else { return }
            highlightProtect = on
            if !on { highlightGuard.reset() }
            applyTotalBias()
        }
    }

    private func handleHighlight(_ m: HighlightMeasurement) {
        // 只在系统连续自动曝光时介入；长按后由设备对选点连续测光，不再调整
        guard highlightProtect, meteringMode == .continuous, let device = deviceInput?.device,
              device.exposureMode == .continuousAutoExposure, !device.isAdjustingExposure else { return }
        guard inFlight.isEmpty else { return }
        let iso = naturalISO(device)
        _ = highlightGuard.update(m, iso: iso)
        // 高光保护变了，或者光线变化让 ISO 跨过了限幅门槛，都要重新设置
        if abs(extraBias(iso: iso, device: device) - appliedExtra) > 0.01 { applyTotalBias() }
    }

    /// 自动曝光保护总开关。
    func setCaptureReserve(_ on: Bool) {
        sessionQueue.async { [self] in
            guard exposureProtectionEnabled != on else { return }
            exposureProtectionEnabled = on
            applyTotalBias()
        }
    }

    /// 自动曝光时可使用的负片 / 黑白负片曝光余量。
    func setFilmHeadroom(_ ev: Float) {
        sessionQueue.async { [self] in
            guard abs(filmHeadroom - ev) > 0.001 else { return }
            filmHeadroom = ev
            applyTotalBias()
        }
    }

    /// 不压暗时相机本来会用的 ISO：当前 ISO 加回已经压掉的量。
    /// 暗处快门已经到 1/15 秒上限，压暗全部落在 ISO 上，这样算正好；光线好时一部分压在快门上，这样算偏高，限幅更保守。
    /// （直接用当前 ISO 会越压 ISO 越低、允许压得越多，暗处会一路压到 −2 档。）
    private func naturalISO(_ device: AVCaptureDevice) -> Float {
        device.iso * exp2f(-min(appliedExtra, 0))
    }

    /// 额外曝光补偿（≤ 0）= 高光保护 + 宽容度预留，按 ISO 限幅：
    /// 光线好时（ISO < 400）合计最多少曝光 2 档（低 ISO 下补回 2 档的噪点很少），越暗允许得越少，避免暗部噪点太多。
    private func extraBias(iso: Float, device: AVCaptureDevice) -> Float {
        guard exposureProtectionEnabled, meteringMode == .continuous else { return 0 }
        let floor: Float = iso >= 3200 ? -0.3 : (iso >= 1600 ? -0.5 : (iso >= 800 ? -1.0 : (iso >= 400 ? -1.5 : -2.0)))
        let guardBias = highlightProtect ? highlightGuard.bias : 0
        let requested = min(guardBias, max(-filmHeadroom, floor))
        return LiveMetering.effectiveReserve(userEV: currentBias, requested: requested,
                                              range: device.minExposureTargetBias...device.maxExposureTargetBias)
    }

    /// 实际曝光补偿 = 用户的补偿 + 高光保护 + 宽容度预留
    private func applyTotalBias() {
        guard let device = deviceInput?.device else { return }
        let extra = extraBias(iso: naturalISO(device), device: device)
        do {
            try device.lockForConfiguration()
            setBiasLocked(device, extra: extra)
            device.unlockForConfiguration()
        } catch {}
    }

    /// 设备加锁成功后才同步取景和拍摄使用的预留量。
    private func setBiasLocked(_ device: AVCaptureDevice, extra: Float) {
        meteringGeneration &+= 1
        let generation = meteringGeneration
        let target = targetBias(device, extra: extra)
        if pendingBias != target,
           pendingBias != nil || abs(device.exposureTargetBias - target) > 0.001 {
            pendingBias = target
            biasCommand &+= 1
            let command = biasCommand
            device.setExposureTargetBias(target) { [weak self] firstFrame in
                guard let self else { return }
                self.sessionQueue.async {
                    guard self.biasCommand == command else { return }
                    let time = firstFrame.seconds
                    self.firstBiasedFrame = time.isFinite ? time : nil
                    self.pendingBias = nil
                }
            }
        }
        let next = CameraMetering(lens: LensKind.forDevice(device), mode: meteringMode,
                                  userEV: currentBias, reserve: extra, protect: highlightProtect,
                                  generation: generation)
        metering = next
        preview.setMetering(next)
        onHighlightBias?(next.reserve)
    }

    /// 设到设备上的曝光补偿。手动曝光（含快门优先 / ISO 优先）时为 0：
    /// 那时用户的补偿由 App 的跟随测光直接处理，测光读数也以 0 为准。
    private func targetBias(_ device: AVCaptureDevice, extra: Float) -> Float {
        if meteringMode == .locked { return device.exposureTargetBias }
        if manualExposureActive { return 0 }
        return min(max(currentBias + extra, device.minExposureTargetBias), device.maxExposureTargetBias)
    }

    // MARK: - 启动 / 停止

    func start() {
        sessionQueue.async { [self] in
            // 保险：上次用“光学防抖包围曝光”拍照时 App 退出了（可能是系统不接受这种拍法而闪退），以后改回普通拍法
            let d = UserDefaults.standard
            if d.bool(forKey: Self.lensOISPendingKey) {
                d.set(false, forKey: Self.lensOISPendingKey)
                d.set(true, forKey: Self.lensOISDisabledKey)
                onNotice?("上次拍照时 App 意外退出，已关闭“拍 RAW 时明确打开光学防抖”，改回普通拍法。")
            }
            wantsRunning = true
            if !isConfigured { configureSession() }
            if isConfigured && !session.isRunning { session.startRunning() }
        }
    }

    /// 切换“主摄 4800 万 ProRAW”。只影响主摄（1x / 2x）；超广角和长焦本来就是 1200 万，继续用单帧 Bayer RAW。
    func setProRAW48(_ on: Bool) {
        sessionQueue.async { [self] in
            guard proRAWPreferred != on else { return }
            proRAWPreferred = on
            guard isConfigured, let device = deviceInput?.device, Self.isBackWide(device) else { return }
            _ = attach(device: device)
        }
    }

    /// 前置摄像头是否镜像（取景框和照片一起变，所见即所得）
    func setMirrorFront(_ on: Bool) {
        sessionQueue.async { [self] in
            guard mirrorFront != on else { return }
            mirrorFront = on
            guard isConfigured, let device = deviceInput?.device, device.position == .front else { return }
            session.beginConfiguration()
            configureConnections(device)
            session.commitConfiguration()
        }
    }

    /// 后置主摄（前置摄像头的类型也是 builtInWideAngleCamera，要看位置）
    private static func isBackWide(_ device: AVCaptureDevice) -> Bool {
        device.deviceType == .builtInWideAngleCamera && device.position == .back
    }

    func stop() {
        sessionQueue.async { [self] in
            wantsRunning = false
            if session.isRunning { session.stopRunning() }
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        // 不让会话自动把色彩空间改成 P3 / HLG，我们自己指定 sRGB
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }

        // 拍照管线的“最高画质优先级”：只有 4800 万 ProRAW 需要 .quality（Apple 开发者论坛的实测结论）。
        // 单帧 Bayer RAW 每张都用 .speed，用不到多帧合成，管线按 .speed 配置就够了，见 applyPipelineWeight。
        photoOutput.maxPhotoQualityPrioritization = proRAWPreferred ? .quality : .speed

        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            onError?("无法添加拍照输出。")
            return
        }
        session.addOutput(photoOutput)

        // 取景流用相机原生的 YUV 4:2:0（苹果示例的默认做法）：比 BGRA 少一次颜色转换、内存带宽减半。
        // Core Image 会按缓冲区自带的矩阵转换成 RGB，画面和以前一样。不支持时退回 BGRA。
        let yuv = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let pixelFormat = videoOutput.availableVideoPixelFormatTypes.contains(yuv) ? yuv : kCVPixelFormatType_32BGRA
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat)]
        videoOutput.alwaysDiscardsLateVideoFrames = true
        // 取景只需要屏幕大小的画面（省电、保证 30fps）。
        // 注意顺序：必须先关掉“自动决定缓冲区尺寸”，才能设置 deliversPreviewSizedOutputBuffers，否则系统直接抛异常闪退。
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = true
        videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
        } else {
            session.commitConfiguration()
            onError?("无法添加取景视频输出。")
            return
        }
        session.commitConfiguration()

        // 探测每颗镜头是否支持 Bayer RAW；不支持的自动隐藏
        var options: [LensOption] = []
        let teleLabel = Self.teleLabel()
        for kind in [LensKind.ultraWide, .wide, .tele] {
            guard let device = AVCaptureDevice.default(kind.deviceType, for: .video, position: .back) else { continue }
            if attach(device: device) {
                devices[kind] = device
                switch kind {
                case .ultraWide:
                    options.append(LensOption(kind: .ultraWide, label: "0.5", zoom: 0.5))
                case .wide:
                    options.append(LensOption(kind: .wide, label: "1", zoom: 1))
                    options.append(LensOption(kind: .wide2x, label: "2", zoom: 2))
                case .tele:
                    options.append(LensOption(kind: .tele, label: teleLabel, zoom: CGFloat(Double(teleLabel) ?? 3)))
                case .wide2x, .front:
                    break
                }
            }
        }
        // 前置摄像头：启动时不探测（每探测一颗镜头相机都要重新配置，会拖慢启动），第一次切过去时再确认能不能拍 RAW
        if let front = AVCaptureDevice.default(LensKind.front.deviceType, for: .video, position: .front) {
            devices[.front] = front
        }

        let startKind: LensKind
        if devices[.wide] != nil {
            startKind = .wide
        } else if let first = options.first?.kind.physical {
            startKind = first
        } else {
            onError?("没有找到支持 Bayer RAW 的后置镜头。")
            return
        }
        guard let startDevice = devices[startKind], attach(device: startDevice) else {
            onError?("相机初始化失败。")
            return
        }
        // 真正的 2× 长焦可用时，不再同时展示同倍率的主摄数码裁切。
        if options.contains(where: { $0.kind == .tele && $0.zoom == 2 }) {
            options.removeAll { $0.kind == .wide2x }
        }
        activeLens = startKind
        isConfigured = true
        addSessionObservers()
        _ = readiness
        onReady?(options.sorted { $0.kind.order < $1.kind.order }, biasRange(startDevice), startKind, devices[.front] != nil)
    }

    private func biasRange(_ device: AVCaptureDevice) -> ClosedRange<Float> {
        let lo = max(device.minExposureTargetBias, -3)
        let hi = min(device.maxExposureTargetBias, 3)
        return lo < hi ? lo...hi : -2...2
    }

    private static func teleLabel() -> String {
        func factors(_ type: AVCaptureDevice.DeviceType) -> [Double] {
            AVCaptureDevice.default(type, for: .video, position: .back)?
                .virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue } ?? []
        }
        let z = LensOption.teleZoom(triple: factors(.builtInTripleCamera), dual: factors(.builtInDualCamera))
        return z == z.rounded() ? String(Int(z)) : String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), z)
    }

    // MARK: - 设备与格式

    /// 把设备接到会话上，选格式，关闭系统算法，确认 Bayer RAW 可用。
    private func attach(device: AVCaptureDevice) -> Bool {
        let want48 = proRAWPreferred && Self.isBackWide(device)
        let cacheKey = device.uniqueID + (want48 ? "|48" : "|12")

        // 快速路径（换镜头时几乎总是走这里：启动时已经为每颗镜头选好了格式）：
        // 换输入、设格式、关系统算法放在同一次会话配置里提交，相机只重新配置一次（苹果推荐的做法）。
        if let cached = chosenFormats[cacheKey] {
            session.beginConfiguration()
            if let old = deviceInput {
                session.removeInput(old)
                deviceInput = nil
            }
            guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
                session.commitConfiguration()
                return false
            }
            session.addInput(input)
            deviceInput = input
            do {
                try device.lockForConfiguration()
                if device.activeFormat != cached { device.activeFormat = cached }
                device.unlockForConfiguration()
            } catch {}
            configureLocked(device)
            applyPipelineWeight()
            configureConnections(device)
            session.commitConfiguration()
            switchMark("提交配置")
            // 刚提交配置时，拍照输出“可用的 RAW 格式”列表可能还没跟上新镜头（短暂为空）。
            // 这颗镜头这个格式以前已经确认过能拍 RAW，所以这里稍等它跟上（每 20 毫秒看一次，最多 0.5 秒），
            // 而不是马上走下面的完整流程（重新接镜头、逐个试格式，每一步都让相机再重新配置一次，要多花 1 秒多）。
            if let waited = waitForRAW(maxMS: 500) {
                switchMark(waited == 0 ? "RAW 就绪" : "RAW 就绪（等了 \(waited) 毫秒）")
                finishAttach(device)
                switchMark("收尾")
                return true
            }
            switchMark("快速路径失败，走完整流程")
        }

        session.beginConfiguration()
        if let old = deviceInput {
            session.removeInput(old)
            deviceInput = nil
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            session.commitConfiguration()
            return false
        }
        session.addInput(input)
        deviceInput = input
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        applyPipelineWeight()
        configureConnections(device)
        session.commitConfiguration()

        var ok = false
        do {
            // 优先选择：8 位 SDR（非 10 位 HDR 视频格式）、支持 sRGB、4:3、支持 1200 万像素拍照的格式
            // （ProRAW 模式下改为优先支持 4800 万的格式），并确认 RAW 真的可用。
            // 每试一个格式相机都要重新配置一次，所以只试排名最前的两个；提交后稍等“可用 RAW 格式”列表跟上。
            for (i, format) in Self.rankedFormats(for: device, want48: want48).prefix(2).enumerated() {
                apply(format: format, to: device)
                if waitForRAW(maxMS: device.position == .front ? 600 : 250) != nil {
                    chosenFormats[cacheKey] = format
                    switchMark("候选格式 \(i + 1) 可用")
                    ok = true
                    break
                }
                switchMark("候选格式 \(i + 1) 拍不了 RAW")
            }
        }
        if !ok {
            // 退回系统 .photo 预设（有的机型 / 系统版本只有它选的格式能拍 Bayer RAW）
            session.beginConfiguration()
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            session.commitConfiguration()
            configureLocked(device)
            ok = waitForRAW(maxMS: device.position == .front ? 800 : 500) != nil
            if ok {
                // 记住系统预设选中的格式：之后换镜头直接走快速路径（以前没记，每次换镜头都把上面的流程重走一遍，近 2 秒）
                chosenFormats[cacheKey] = device.activeFormat
                switchMark("系统预设格式可用（已记住）")
            }
        }

        if ok { finishAttach(device) }
        switchMark(ok ? "完整流程完成" : "完整流程失败")
        return ok
    }

    /// 刚提交会话配置时，拍照输出“可用的 RAW 格式”列表可能还没跟上新的输入/格式。
    /// 每 20 毫秒检查一次，最多等 maxMS 毫秒。返回实际等了多少毫秒；等不到返回 nil。
    private func waitForRAW(maxMS: Int) -> Int? {
        var waited = 0
        while !refreshRAWFormat() {
            if waited >= maxMS { return nil }
            Thread.sleep(forTimeInterval: 0.02)
            waited += 20
        }
        return waited
    }

    /// 换镜头分步计时（只在换镜头过程中记录；sessionQueue 上调用）
    private func switchMark(_ step: String) {
        guard let t0 = switchStepStart else { return }
        let now = CACurrentMediaTime()
        switchSteps.append("\(step) \(Int((now - t0) * 1000))")
    }

    /// 取景视频和拍照的连接方向 / 镜像（必须在 begin/commitConfiguration 之内调用：
    /// 换输入时系统会新建连接，属性回到默认值；会话运行中单独改连接属性会让相机多重新配置一次）。
    /// · 后置：取景视频保持传感器原始方向（取景处理里转成竖屏），不镜像——和以前完全一样。
    /// · 前置：取景视频由系统转成竖屏（90°），镜像按设置。用系统对“竖屏 + 是否镜像”的定义去转，
    ///   不自己假设前置传感器的读出方向。
    /// · 拍照：一律不镜像（RAW 的旋转 / 镜像只是元数据），需要镜像时在冲洗时翻转，和取景框一致。
    private func configureConnections(_ device: AVCaptureDevice) {
        let front = device.position == .front
        if let c = videoOutput.connection(with: .video) {
            let angle: CGFloat = front ? 90 : 0
            if c.isVideoRotationAngleSupported(angle), c.videoRotationAngle != angle {
                c.videoRotationAngle = angle
            }
            if c.isVideoMirroringSupported {
                c.automaticallyAdjustsVideoMirroring = false
                let m = front && mirrorFront
                if c.isVideoMirrored != m { c.isVideoMirrored = m }
            }
        }
        if let c = photoOutput.connection(with: .video), c.isVideoMirroringSupported {
            c.automaticallyAdjustsVideoMirroring = false
            if c.isVideoMirrored { c.isVideoMirrored = false }
        }
    }

    /// 拍照管线按实际要拍的东西配置，越轻换镜头时重新配置越快（必须在 begin/commitConfiguration 之内调用）。
    /// - 最高画质优先级：只有 ProRAW 需要 .quality；Bayer RAW 只拍单帧（.speed），.quality 会让系统为
    ///   多帧合成多准备一套缓冲区，每次换镜头都要重新分配。
    /// - 零快门延迟（iOS 17 起系统默认打开）：系统一直缓存一圈全尺寸画面，按快门时从里面取帧，同样每次换镜头都要重建。
    ///   单帧 Bayer RAW 用不上，只在 ProRAW 时保留系统默认。
    private func applyPipelineWeight() {
        let q: AVCapturePhotoOutput.QualityPrioritization = proRAWPreferred ? .quality : .speed
        if photoOutput.maxPhotoQualityPrioritization != q {
            photoOutput.maxPhotoQualityPrioritization = q
        }
        if photoOutput.isZeroShutterLagSupported, photoOutput.isZeroShutterLagEnabled != proRAWPreferred {
            photoOutput.isZeroShutterLagEnabled = proRAWPreferred
        }
    }

    private func finishAttach(_ device: AVCaptureDevice) {
        // 取景防抖：用 iOS 17 起的“取景优化”防抖（.previewOptimized，苹果为拍照取景设计：延迟低、裁切少）。
        // 以前关掉了（怕取景比照片裁得多），结果取景框跟着手抖，长焦尤其明显，看起来像“防抖没生效”。
        // 拍照本身不受这个设置影响：照片用的是拍照输出，主摄和长焦的光学防抖由系统在曝光时自动使用（超广角没有光学防抖）。
        // 代价：取景画面四边会比照片少一点。
        // 选格式时已经优先选支持取景防抖的格式（见 rankedFormats）；这个格式不支持“取景优化”时退一步用标准防抖
        // （视频录制用的那种，更稳，但取景会晚一两帧、裁得多一点）；两种都不支持才关闭，并在界面提示。
        // 只在需要改时才设（会话运行中改连接属性会让相机再重新配置一次）
        if let c = videoOutput.connection(with: .video) {
            let want = Self.previewStabilization(for: device.activeFormat)
            if c.isVideoStabilizationSupported, c.preferredVideoStabilizationMode != want {
                c.preferredVideoStabilizationMode = want
            }
            if want == .off || !c.isVideoStabilizationSupported {
                onNotice?("这颗镜头的取景画面没有防抖（拍照的光学防抖不受影响）")
            }
        }
        // 旋转协调器：拍摄时读取“水平拍摄角度”，写入照片方向（Apple 的 AVCam 示例也在非主线程创建）
        rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        observeDevice(device)
        reportCapabilities(device)
    }

    private func apply(format: AVCaptureDevice.Format, to device: AVCaptureDevice) {
        session.beginConfiguration()
        do {
            try device.lockForConfiguration()
            device.activeFormat = format
            device.unlockForConfiguration()
        } catch {}
        session.commitConfiguration()
        configureLocked(device)
    }

    /// 关闭硬件层面的 HDR 与局部色调映射，色彩空间设为 sRGB。
    private func configureLocked(_ device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
        } catch {
            return
        }
        defer { device.unlockForConfiguration() }
        let f = device.activeFormat

        // 每一项都只在值不同时才设置（每次设置都可能让相机重新配置，换镜头会多卡一下）
        if f.supportedColorSpaces.contains(.sRGB), device.activeColorSpace != .sRGB {
            device.activeColorSpace = .sRGB   // 不使用 P3 / HLG / Apple Log
        }
        // 视频取景优先使用设备的几何校正。RAW 只由 CIRAWFilter 按文件标定校正一次。
        if device.deviceType == .builtInUltraWideCamera, device.isGeometricDistortionCorrectionSupported,
           !device.isGeometricDistortionCorrectionEnabled {
            device.isGeometricDistortionCorrectionEnabled = true
        }
        // 必须先关掉“自动调整”，才能手动设置 isVideoHDREnabled，否则会抛异常
        if device.automaticallyAdjustsVideoHDREnabled { device.automaticallyAdjustsVideoHDREnabled = false }
        if f.isVideoHDRSupported, device.isVideoHDREnabled {
            device.isVideoHDREnabled = false
        }
        // ⚠️ 关于 isGlobalToneMappingEnabled（与需求原文不同，这里设为 true，原因如下）：
        // Apple 文档：默认值 false 表示“不同像素可以使用不同的色调曲线”，也就是局部色调映射；
        // 设为 true 才是“整幅画面用同一条全局色调曲线”。我们的目标是去掉局部色调映射，
        // 所以在格式支持时把它打开（true）。如果设为 false，等于保留系统默认的局部色调映射。
        if f.isGlobalToneMappingSupported, !device.isGlobalToneMappingEnabled {
            device.isGlobalToneMappingEnabled = true
        }
        let thirty = CMTime(value: 1, timescale: 30)
        if f.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }),
           CMTimeCompare(device.activeVideoMinFrameDuration, thirty) != 0 {
            device.activeVideoMinFrameDuration = thirty
        }
        // 手动对焦不跨镜头保留；手动 ISO / 快门保留（按新镜头的范围限幅）
        if manualFocus != nil {
            manualFocus = nil
            onManualFocusReset?()
        }
        // 物理设备会保留上次点按的位置。重新接入时联动复位位置、模式和区域监听。
        setFocusExposure(device, point: CGPoint(x: 0.5, y: 0.5), focus: .continuousAutoFocus,
                         exposure: .continuousAutoExposure, monitorSubjectAreaChange: false)
        resetExposureTiming()
        applyExposureMode(device)
        applyWhiteBalance(to: device, switchingLens: true)
        meteringMode = manualExposureActive ? .manual : .continuous
        onExposureLock?(false)
        // 上一颗镜头的曝光余量和“不可恢复光源”判断不适用于新视角。
        highlightGuard.reset()
        setBiasLocked(device, extra: extraBias(iso: device.iso, device: device))
        onSpotMetering?(false)    // 换镜头后回到连续自动测光
    }

    /// 选择 RAW 格式和照片尺寸。
    /// · 默认：单帧 Bayer RAW。系统对第三方 App 的 Bayer RAW 上限是 1200 万像素（4800 万传感器会合并像素），这是系统限制。
    /// · 设置里打开 ProRAW 且当前是主摄：Apple ProRAW 4800 万（8064×6048）。
    ///   ⚠️ ProRAW 由系统生成，已经包含 Apple 的多帧合成和降噪，这部分无法关闭；
    ///   App 只能在冲洗时关掉它附带的局部色调映射，并且不再额外锐化。
    private func refreshRAWFormat() -> Bool {
        guard let device = deviceInput?.device else { return false }
        let dims = device.activeFormat.supportedMaxPhotoDimensions
        func area(_ d: CMVideoDimensions) -> Int { Int(d.width) * Int(d.height) }
        let big = dims.filter { area($0) >= 40_000_000 }.max { area($0) < area($1) }

        let useProRAW = proRAWPreferred && Self.isBackWide(device)
            && big != nil && photoOutput.isAppleProRAWSupported
        let front = device.position == .front
        if front {
            if frontBayerConfirmed.contains(device.uniqueID) {
                // 已确认这颗前置能拍单帧 Bayer RAW（iOS 27 实测可以）：不再打开 ProRAW
                // （多准备一套 ProRAW 管线，每次切前置还要多重新配置一次相机）
                if photoOutput.isAppleProRAWEnabled { photoOutput.isAppleProRAWEnabled = false }
            } else if photoOutput.isAppleProRAWSupported && !photoOutput.isAppleProRAWEnabled {
                // 还不知道有没有 Bayer RAW（较早的 iOS 前置只给 ProRAW）：先打开 ProRAW 作为后备，下面优先选 Bayer。
                // 打开后在这里不再关掉：刚换镜头时“是否支持 ProRAW”可能短暂读到 false，来回开关会让相机反复重新配置
                photoOutput.isAppleProRAWEnabled = true
            }
        } else if photoOutput.isAppleProRAWEnabled != useProRAW {
            photoOutput.isAppleProRAWEnabled = useProRAW
        }

        let available = photoOutput.availableRawPhotoPixelFormatTypes
        rawFormat = nil
        if useProRAW {
            rawFormat = available.first { AVCapturePhotoOutput.isAppleProRAWPixelFormat($0) }
            if rawFormat == nil {
                // ProRAW 意外不可用：退回 Bayer RAW（下面会通过 onCaptureInfo 显示实际格式）
                photoOutput.isAppleProRAWEnabled = false
            }
        }
        if rawFormat == nil {
            rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first {
                AVCapturePhotoOutput.isBayerRAWPixelFormat($0)
            }
        }
        if front, let r = rawFormat, AVCapturePhotoOutput.isBayerRAWPixelFormat(r) {
            frontBayerConfirmed.insert(device.uniqueID)
        }
        if rawFormat == nil && front {
            // 前置没有 Bayer RAW（较早的 iOS）→ ProRAW
            rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first {
                AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
            }
        }
        guard let raw = rawFormat else { return false }
        proRAWActive = AVCapturePhotoOutput.isAppleProRAWPixelFormat(raw)
        proRAW48Active = proRAWActive && useProRAW

        // 照片尺寸：必须从当前格式支持的列表里选，否则系统会抛异常
        let target: CMVideoDimensions?
        if proRAW48Active {
            target = big
        } else {
            target = dims.min { abs(area($0) - 12_000_000) < abs(area($1) - 12_000_000) }
        }
        // 只在尺寸真的变化时才设置：会话运行中改照片尺寸会让整条拍摄管线重新配置一次（苹果文档），
        // 主摄 / 超广角 / 长焦都是 4032×3024，换镜头时不用重设
        if let target, target.width != photoOutput.maxPhotoDimensions.width
            || target.height != photoOutput.maxPhotoDimensions.height {
            photoOutput.maxPhotoDimensions = target
        }
        onCaptureInfo?(proRAWActive, area(photoOutput.maxPhotoDimensions))
        return true
    }

    /// 取景防抖：优先“取景优化”（苹果为拍照取景设计，延迟低、裁切少），其次标准防抖，都不支持才关闭
    static func previewStabilization(for format: AVCaptureDevice.Format) -> AVCaptureVideoStabilizationMode {
        if format.isVideoStabilizationModeSupported(.previewOptimized) { return .previewOptimized }
        if format.isVideoStabilizationModeSupported(.standard) { return .standard }
        return .off
    }

    private static func rankedFormats(for device: AVCaptureDevice, want48: Bool) -> [AVCaptureDevice.Format] {
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        var scored: [(format: AVCaptureDevice.Format, score: Double)] = []
        for f in device.formats {
            let desc = f.formatDescription
            let sub = CMFormatDescriptionGetMediaSubType(desc)
            guard sub == full || sub == video else { continue }            // 8 位，排除 10 位 HDR 视频格式
            let d = CMVideoFormatDescriptionGetDimensions(desc)
            guard d.height > 0 else { continue }
            let aspect = Double(d.width) / Double(d.height)
            guard abs(aspect - 4.0 / 3.0) < 0.02 else { continue }
            guard f.supportedColorSpaces.contains(.sRGB) else { continue }
            guard f.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= 29 }) else { continue }

            var score = 0.0
            let photoAreas = f.supportedMaxPhotoDimensions.map { Int($0.width) * Int($0.height) }
            if photoAreas.contains(where: { $0 >= 11_000_000 && $0 <= 12_600_000 }) { score += 100 }
            if want48 {
                if (photoAreas.max() ?? 0) >= 40_000_000 { score += 200 }
            } else if (photoAreas.max() ?? 0) > 13_000_000 {
                score -= 15
            }
            score -= abs(Double(d.width) - 1920) / 200
            if sub == full { score += 2 }
            if f.isGlobalToneMappingSupported { score += 3 }
            // 支持取景防抖的格式优先（不影响拍照画质：照片尺寸、RAW 由上面的条件决定）。
            // 以前选格式不看防抖，选中的格式不支持“取景优化”防抖，取景框一直没有防抖。
            switch previewStabilization(for: f) {
            case .previewOptimized: score += 40
            case .standard: score += 20
            default: break
            }
            scored.append((f, score))
        }
        return scored.sorted { $0.score > $1.score }.map { $0.format }
    }

    // MARK: - 镜头切换

    func select(lens: LensKind) {
        let t0 = CACurrentMediaTime()   // 从点按算起（包括排队等相机队列的时间）
        sessionQueue.async { [self] in
            guard isConfigured else { return }
            let target = lens.physical
            let current = activeLens.physical
            if target == current {
                activeLens = lens
                let range = deviceInput.map { biasRange($0.device) } ?? -2...2
                onLensChanged?(lens, true, range)
                return
            }
            guard let device = devices[target] else {
                onLensChanged?(activeLens, false, -2...2)
                return
            }
            // 自动白平衡交接：记下旧镜头当前测得的光源（色温/色调），新镜头从同一个光源起步
            wbHandoff = nil
            if deviceWB == .auto, let old = deviceInput?.device, old.whiteBalanceMode != .locked {
                let tt = old.currentTemperatureAndTint
                if tt.temperature.isFinite, tt.tint.isFinite, tt.temperature > 1000 { wbHandoff = tt }
            }
            // 不清空取景画面：切换期间保留最后一帧（界面上加一层模糊），和系统相机一样
            switchTimingLock.lock(); switchStartedAt = nil; switchTimingLock.unlock()
            switchStepStart = t0
            switchSteps = ["开始 \(Int((CACurrentMediaTime() - t0) * 1000))"]
            let attached = attach(device: device)
            let steps = switchSteps.joined(separator: " → ")
            switchStepStart = nil
            onLensSteps?(steps)
            if attached {
                switchTimingLock.lock()
                switchStartedAt = t0
                switchConfigMS = Int((CACurrentMediaTime() - t0) * 1000)
                switchTarget = device
                switchTimingLock.unlock()
                activeLens = lens
                preview.resetAutoExposure()
                onLensChanged?(lens, true, biasRange(device))
            } else {
                if let back = devices[current] { _ = attach(device: back) }
                let range = deviceInput.map { biasRange($0.device) } ?? -2...2
                if target == .front {
                    onNotice?("这台手机的前置摄像头拍不了 RAW（系统既不提供 Bayer RAW 也不提供 ProRAW），已留在后置。")
                }
                onLensChanged?(activeLens, false, range)
            }
        }
    }

    // MARK: - 对焦 / 测光 / 曝光补偿

    /// devicePoint：设备坐标（0…1，横屏传感器方向）
    /// - Parameter meter: false = 只对焦（点按），测光不变：整体测光、高光保护、宽容度预留照常；
    ///                    true = 对焦并以这一点测光（长按）
    func focus(at devicePoint: CGPoint, meter: Bool) {
        sessionQueue.async { [self] in
            guard let device = deviceInput?.device else { return }
            // 手动曝光时不测光（长按只对焦）；手动对焦时不对焦
            let meter = meter && meteringMode != .locked && !manualExposureActive && device.isExposurePointOfInterestSupported
                && device.isExposureModeSupported(.continuousAutoExposure)
            if !meter && manualFocus != nil { return }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            if !meter {
                // 只对焦：在该点对焦一次后保持；画面主体明显变化时（subjectAreaDidChange）回到中心连续对焦
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
                device.isSubjectAreaChangeMonitoringEnabled = true
                device.unlockForConfiguration()
                return
            }
            // 区域变化通知只恢复对焦，点测光持续到用户取消或切换曝光模式。
            setFocusExposure(device, point: devicePoint,
                             focus: .autoFocus, exposure: .continuousAutoExposure, monitorSubjectAreaChange: true)
            device.unlockForConfiguration()
            // 以这一点为准测光：高光保护和 App 的自动亮度都让开，亮度由相机对这一点的测光决定
            meteringMode = .spot
            highlightGuard.reset()
            applyTotalBias()
            onSpotMetering?(true)
        }
    }

    /// 取消点测光：回到画面中心的连续对焦 / 整体测光，高光保护和宽容度预留重新生效
    func resetMetering() {
        sessionQueue.async { [self] in
            guard spotActive, let device = deviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            setFocusExposure(device, point: CGPoint(x: 0.5, y: 0.5),
                             focus: .continuousAutoFocus, exposure: .continuousAutoExposure,
                             monitorSubjectAreaChange: false)
            device.unlockForConfiguration()
            meteringMode = .continuous
            applyTotalBias()
            onSpotMetering?(false)
        }
    }

    /// 设备必须已经 lockForConfiguration。
    /// 手动对焦 / 手动曝光中的那一项不动。
    private func setFocusExposure(_ device: AVCaptureDevice, point: CGPoint,
                                  focus: AVCaptureDevice.FocusMode, exposure: AVCaptureDevice.ExposureMode,
                                  monitorSubjectAreaChange: Bool) {
        if manualFocus == nil {
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = point
            }
            if device.isFocusModeSupported(focus) {
                device.focusMode = focus
            } else if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
        }
        if !manualExposureActive {
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = point
            }
            if device.isExposureModeSupported(exposure) {
                device.exposureMode = exposure
            } else if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
        }
        device.isSubjectAreaChangeMonitoringEnabled = monitorSubjectAreaChange
    }

    // MARK: - 手动对焦 / 手动曝光

    /// position：0 = 最近 … 1 = 最远；nil = 回到连续自动对焦（画面中心）
    func setManualFocus(_ position: Float?) {
        sessionQueue.async { [self] in
            guard let device = deviceInput?.device else { return }
            if position != nil && !device.isLockingFocusWithCustomLensPositionSupported { return }
            manualFocus = position.map { min(max($0, 0), 1) }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            if let p = manualFocus {
                device.setFocusModeLocked(lensPosition: p, completionHandler: nil)
            } else {
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            }
            device.unlockForConfiguration()
        }
    }

    /// iso / shutter（秒）：nil = 这一项自动。两个都 nil = 回到相机自动曝光（App 的自动亮度、高光保护重新生效）。
    func setManualExposure(iso: Float?, shutter: Double?) {
        sessionQueue.async { [self] in
            guard let device = deviceInput?.device else {
                manualISO = iso
                manualShutter = shutter
                return
            }
            let requestsManual = iso != nil || shutter != nil
            guard !requestsManual || device.isExposureModeSupported(.custom) else { return }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            let previous = meteringMode
            manualISO = iso
            manualShutter = shutter
            if requestsManual && previous != .manual {
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                meteringMode = .manual
                highlightGuard.reset()
                if previous == .spot { onSpotMetering?(false) }
                if previous == .locked { onExposureLock?(false) }
            } else if !requestsManual && previous == .manual {
                meteringMode = .continuous
            }
            applyExposureMode(device)
            device.unlockForConfiguration()
            if meteringMode != previous { applyTotalBias() }
            if !manualExposureActive { onMeterOffset?(0) }
        }
    }

    /// 按当前的手动设置设好曝光模式。设备必须已经 lockForConfiguration。
    private func applyExposureMode(_ device: AVCaptureDevice) {
        if manualExposureActive, device.isExposureModeSupported(.custom) {
            let f = device.activeFormat
            let iso = min(max(manualISO ?? device.iso, f.minISO), f.maxISO)
            let current = CMTimeGetSeconds(device.exposureDuration)
            let range = shutterRange(device)
            let t = min(max(manualShutter ?? (current.isFinite && current > 0 ? current : 1.0 / 60), range.lowerBound),
                        manualShutter == nil ? min(range.upperBound, Self.slowestAutoShutter(device)) : range.upperBound)
            applyFrameLimits(device, exposure: t)
            configureManualExposure(device, duration: Self.exposureDuration(t, device), iso: iso)
        } else {
            manualCommand &+= 1
            manualPending = false
            firstManualFrame = nil
            applyFrameLimits(device, exposure: 0)
            if device.exposureMode == .custom, device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
        }
    }

    private func resetExposureTiming() {
        biasCommand &+= 1
        pendingBias = nil
        firstBiasedFrame = nil
        manualCommand &+= 1
        manualPending = false
        firstManualFrame = nil
    }

    /// 封装手动和半自动曝光命令。调用时持有设备配置锁。
    private func configureManualExposure(_ device: AVCaptureDevice, duration: CMTime, iso: Float) {
        manualCommand &+= 1
        manualPending = true
        let command = manualCommand
        device.setExposureModeCustom(duration: duration, iso: iso) { [weak self] firstFrame in
            guard let self else { return }
            self.sessionQueue.async {
                guard self.manualCommand == command else { return }
                let time = firstFrame.seconds
                self.firstManualFrame = time.isFinite ? time : nil
                self.manualPending = false
            }
        }
    }

    /// 手动快门的范围（秒）：格式允许的最短…最长曝光，且不超过这个格式最低帧率对应的帧间隔
    private func shutterRange(_ device: AVCaptureDevice) -> ClosedRange<Double> {
        let f = device.activeFormat
        let lo = CMTimeGetSeconds(f.minExposureDuration)
        var hi = CMTimeGetSeconds(f.maxExposureDuration)
        if let slowest = f.videoSupportedFrameRateRanges.map(\.minFrameRate).min(), slowest > 0 {
            hi = min(hi, 1 / slowest)
        }
        guard lo.isFinite, hi.isFinite, lo > 0, hi > lo else { return (1.0 / 8000)...(1.0 / 4) }
        return lo...hi
    }

    /// 取景帧率范围：平时最慢 1/15 秒一帧（发热时按系统压力降帧）；手动快门比这更慢时放宽到快门时间。
    /// 设备必须已经 lockForConfiguration。
    private func applyFrameLimits(_ device: AVCaptureDevice, exposure: Double) {
        let fps: Int32 = pressureLevel == .critical ? 15 : (pressureLevel == .serious ? 20 : 30)
        let slowest = Self.slowestAutoShutter(device)
        let base = fps < 30 ? 1.0 / Double(fps) : slowest
        if exposure > base {
            var d = CMTime(seconds: min(exposure, shutterRange(device).upperBound), preferredTimescale: 1_000_000_000)
            // 不能超过格式支持的最长帧间隔（超出 AVFoundation 会抛异常）
            if let longest = device.activeFormat.videoSupportedFrameRateRanges.map(\.maxFrameDuration)
                .max(by: { CMTimeCompare($0, $1) < 0 }), CMTimeCompare(d, longest) > 0 {
                d = longest
            }
            Self.setMaxFrameDuration(device, d)
        } else if fps < 30 {
            Self.setMaxFrameDuration(device, CMTime(value: 1, timescale: fps))
        } else if device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 1 / base + 0.01 }) {
            Self.setMaxFrameDuration(device, CMTime(value: 1, timescale: Int32((1 / base).rounded())))
        } else {
            device.activeVideoMaxFrameDuration = .invalid
        }
    }

    /// 只在值真的变化时才设置：每次设置帧率范围，相机都可能重新配置一次（换镜头时会多卡一下）
    private static func setMaxFrameDuration(_ device: AVCaptureDevice, _ d: CMTime) {
        if CMTimeCompare(device.activeVideoMaxFrameDuration, d) != 0 {
            device.activeVideoMaxFrameDuration = d
        }
    }

    /// 秒 → CMTime，并严格落在格式允许的曝光时间内（超出范围 AVFoundation 会直接抛异常）
    private static func exposureDuration(_ seconds: Double, _ device: AVCaptureDevice) -> CMTime {
        let f = device.activeFormat
        let t = CMTime(seconds: seconds, preferredTimescale: 1_000_000_000)
        if CMTimeCompare(t, f.minExposureDuration) < 0 { return f.minExposureDuration }
        if CMTimeCompare(t, f.maxExposureDuration) > 0 { return f.maxExposureDuration }
        return t
    }

    private func reportCapabilities(_ device: AVCaptureDevice) {
        let f = device.activeFormat
        let r = shutterRange(device)
        var mm: [LensKind: Float] = [:]
        for (kind, d) in devices where d.minimumFocusDistance > 0 {
            mm[kind] = Float(d.minimumFocusDistance)
        }
        onManualCapabilities?(ManualCapabilities(minISO: f.minISO, maxISO: f.maxISO,
                                                 minShutter: r.lowerBound, maxShutter: r.upperBound,
                                                 manualFocus: device.isLockingFocusWithCustomLensPositionSupported,
                                                 customExposure: device.isExposureModeSupported(.custom),
                                                 minFocusMM: mm))
    }

    /// 约 5 次/秒：报告对焦状态；手动曝光时报告测光偏差，
    /// 只手动了一项（快门优先 / ISO 优先）时按相机测光调整另一项，让画面亮度跟着光线走（加上用户的曝光补偿）。
    private func meterTick() {
        guard let device = deviceInput?.device else { return }
        onFocusState?(device.lensPosition, device.isAdjustingFocus)
        guard manualExposureActive, device.exposureMode == .custom else { return }
        let offset = device.exposureTargetOffset
        guard offset.isFinite else { return }
        onMeterOffset?(offset)
        // 全手动：不调
        guard (manualISO == nil) != (manualShutter == nil), !manualPending,
              !device.isAdjustingExposure, inFlight.isEmpty else { return }
        let err = offset - currentBias
        guard abs(err) > 0.15 else { return }
        let factor = Double(exp2f(-err * 0.7))   // 每次修正七成，避免来回振荡
        let f = device.activeFormat
        do {
            try device.lockForConfiguration()
        } catch {
            return
        }
        defer { device.unlockForConfiguration() }
        if manualISO == nil {
            // 快门优先：调 ISO
            let iso = min(max(Float(Double(device.iso) * factor), f.minISO), f.maxISO)
            guard abs(iso - device.iso) > device.iso * 0.03 else { return }
            configureManualExposure(device, duration: AVCaptureDevice.currentExposureDuration, iso: iso)
        } else {
            // ISO 优先：调快门（自动快门最慢 1/15 秒、长焦 1/30 秒，和自动曝光一样，手持不容易糊）
            let range = shutterRange(device)
            let cur = CMTimeGetSeconds(device.exposureDuration)
            guard cur.isFinite, cur > 0 else { return }
            let t = min(max(cur * factor, range.lowerBound), min(range.upperBound, Self.slowestAutoShutter(device)))
            guard abs(t - cur) > cur * 0.03 else { return }
            configureManualExposure(device, duration: Self.exposureDuration(t, device),
                                    iso: AVCaptureDevice.currentISO)
        }
    }

    // MARK: - 会话事件（苹果 AVCam 示例的做法）

    private func addSessionObservers() {
        guard notificationObservers.isEmpty else { return }
        let nc = NotificationCenter.default

        // 会话运行出错：媒体服务被重置时直接重启；其他错误也尝试重启一次
        notificationObservers.append(nc.addObserver(forName: AVCaptureSession.runtimeErrorNotification,
                                                    object: session, queue: nil) { [weak self] note in
            guard let self else { return }
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
            self.sessionQueue.async {
                guard self.wantsRunning else { return }
                if !self.session.isRunning || error?.code == .mediaServicesWereReset {
                    self.session.startRunning()
                }
                if !self.session.isRunning {
                    self.onInterruption?("相机出错，已暂停：\(error?.localizedDescription ?? "未知错误")。切到后台再回来可以重试。")
                }
            }
        })

        // 被打断：来电、其他 App 占用相机、分屏、过热
        notificationObservers.append(nc.addObserver(forName: AVCaptureSession.wasInterruptedNotification,
                                                    object: session, queue: nil) { [weak self] note in
            guard let self else { return }
            var message: String? = "相机已暂停"
            if let raw = note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int,
               let reason = AVCaptureSession.InterruptionReason(rawValue: raw) {
                switch reason {
                case .videoDeviceNotAvailableInBackground:
                    message = nil   // 正常切到后台，不用提示
                case .videoDeviceInUseByAnotherClient:
                    message = "相机正被其他 App 使用"
                case .videoDeviceNotAvailableWithMultipleForegroundApps:
                    message = "分屏或多任务时无法使用相机"
                case .videoDeviceNotAvailableDueToSystemPressure:
                    message = "手机温度过高，相机已暂停，稍后会自动恢复"
                case .audioDeviceInUseByAnotherClient:
                    message = nil   // 不用麦克风
                @unknown default:
                    message = "相机已暂停"
                }
            }
            self.onInterruption?(message)
        })

        notificationObservers.append(nc.addObserver(forName: AVCaptureSession.interruptionEndedNotification,
                                                    object: session, queue: nil) { [weak self] _ in
            self?.onInterruption?(nil)
        })

        // 点按对焦后区域发生变化：仅恢复中心连续对焦
        notificationObservers.append(nc.addObserver(forName: AVCaptureDevice.subjectAreaDidChangeNotification,
                                                    object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            let changed = note.object as? AVCaptureDevice
            self.sessionQueue.async {
                guard let device = self.deviceInput?.device, changed == nil || changed === device else { return }
                do {
                    try device.lockForConfiguration()
                } catch {
                    return
                }
                if self.manualFocus == nil {
                    if device.isFocusPointOfInterestSupported {
                        device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5)
                    }
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    }
                }
                device.isSubjectAreaChangeMonitoringEnabled = false
                device.unlockForConfiguration()
            }
        })
    }

    /// 跟随当前镜头的 KVO：白平衡增益（显示色温，苹果 AVCamManual 的做法）、系统压力（过热降帧，苹果 AVCam 的做法）
    private func observeDevice(_ device: AVCaptureDevice) {
        deviceObservations.removeAll()
        pressureLevel = .nominal   // 新镜头刚设成 30fps
        deviceObservations.append(device.observe(\.deviceWhiteBalanceGains, options: [.initial, .new]) { [weak self] dev, _ in
            guard let self else { return }
            let tt = dev.currentTemperatureAndTint
            guard tt.temperature.isFinite && tt.tint.isFinite else { return }
            // 自动白平衡去偏色要知道系统测得的光源色温（决定往哪个方向校正、校正多少）
            if dev.whiteBalanceMode != .locked { self.preview.setSceneKelvin(tt.temperature, lens: LensKind.forDevice(dev)) }
            guard let cb = self.onWhiteBalanceInfo else { return }
            // 增益每帧都可能微调：色温变化超过 25K 才通知界面，避免主线程被频繁唤醒
            self.wbReportLock.lock()
            let changed = abs(tt.temperature - self.lastReportedKelvin) >= 25
            if changed { self.lastReportedKelvin = tt.temperature }
            self.wbReportLock.unlock()
            if changed { cb(tt.temperature, tt.tint) }
        })
        deviceObservations.append(device.observe(\.systemPressureState, options: [.initial, .new]) { [weak self] dev, _ in
            guard let self else { return }
            let level = dev.systemPressureState.level
            self.sessionQueue.async { self.applySystemPressure(level, to: dev) }
        })
    }

    /// 自动曝光时快门最慢多少秒（手持不糊）。
    /// 依据：35mm 摄影的“安全快门 ≈ 1 / 等效焦距”经验法则，再算上光学防抖。
    /// - 主摄（24mm，有光学防抖）、超广角（13mm，没有光学防抖）：1/15 秒，在经验法则（1/24、1/13 秒）附近或更安全；
    /// - 长焦（iPhone 15 Pro 为 77mm）：经验法则要 1/77 秒。光学防抖能补几档苹果没有公布，按保守的 1.5 档算约 1/30 秒。
    ///   以前长焦也是 1/15 秒：你拍的长焦原片快门 1/15–1/16 秒，比这个安全值慢 1 档。
    /// 光线不够时由 ISO 补（噪点多一点，但不会糊）；手动快门不受这个限制。
    /// 自动曝光允许的最慢快门（秒）。按“安全快门”1 / 等效焦距，像素级清晰再快一倍，光学防抖按 2 档算：
    /// 主摄 24 mm → 1/48 × 4 ≈ 1/12，取 1/15；3x 长焦 77 mm → 1/154 × 4 ≈ 1/38，取 1/30；
    /// 超广角 13 mm 没有光学防抖 → 1/26，取 1/30（以前是 1/15，暗处手一抖就糊）。
    static func slowestAutoShutter(_ device: AVCaptureDevice) -> Double {
        switch device.deviceType {
        case .builtInTelephotoCamera, .builtInUltraWideCamera: return 1.0 / 30
        default: return 1.0 / 15
        }
    }

    /// 暗处最低帧率 = 1 / 最慢自动快门（15fps，长焦 30fps）。默认情况下系统在很暗时会把帧率降得更低，
    /// 取景卡顿、对焦和测光要等更多帧才能完成；手持拍照太慢也容易糊。设备必须已经 lockForConfiguration。
    private static func capSlowestFrameRate(_ device: AVCaptureDevice) {
        let fps = (1 / slowestAutoShutter(device)).rounded()
        guard device.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= fps + 0.01 }) else { return }
        device.activeVideoMaxFrameDuration = CMTime(value: 1, timescale: Int32(fps))
    }

    /// 发热时降低取景帧率（serious → 20fps，critical → 15fps），恢复后回到 30fps。拍照画质不受影响。
    private func applySystemPressure(_ level: AVCaptureDevice.SystemPressureState.Level, to device: AVCaptureDevice) {
        guard device === deviceInput?.device, level != pressureLevel else { return }
        let wasHot = pressureLevel == .serious || pressureLevel == .critical
        pressureLevel = level
        let fps: Int32
        switch level {
        case .serious: fps = 20
        case .critical: fps = 15
        default: fps = 30
        }
        let ranges = device.activeFormat.videoSupportedFrameRateRanges
        guard ranges.contains(where: { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }) else { return }
        do {
            try device.lockForConfiguration()
        } catch {
            return
        }
        device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: fps)
        let t = manualExposureActive ? CMTimeGetSeconds(device.exposureDuration) : 0
        applyFrameLimits(device, exposure: t.isFinite ? t : 0)
        device.unlockForConfiguration()
        if fps < 30 {
            onNotice?("手机较热，取景帧率已临时降低（拍照画质不受影响）")
        } else if wasHot {
            onNotice?("温度已恢复，取景帧率回到 30fps")
        }
    }

    // MARK: - 快门就绪

    func readinessCoordinator(_ coordinator: AVCapturePhotoOutputReadinessCoordinator,
                              captureReadinessDidChange captureReadiness: AVCapturePhotoOutput.CaptureReadiness) {
        // 只在“马上就好 / 正在等上一张拍完”时暂时禁用快门；等待处理时仍然可以继续拍
        let blocked = captureReadiness == .notReadyMomentarily || captureReadiness == .notReadyWaitingForCapture
        onShutterReady?(!blocked)
    }

    func toggleExposureLock() {
        sessionQueue.async { [self] in
            guard let device = deviceInput?.device, !manualExposureActive,
                  device.isExposureModeSupported(.locked),
                  device.isExposureModeSupported(.continuousAutoExposure) else { return }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            let locking = meteringMode != .locked
            if locking {
                device.exposureMode = .locked
                if spotActive { onSpotMetering?(false) }
                meteringMode = .locked
            } else {
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5)
                }
                device.exposureMode = .continuousAutoExposure
                meteringMode = .continuous
                highlightGuard.reset()
            }
            setBiasLocked(device, extra: locking ? appliedExtra : 0)
            device.unlockForConfiguration()
            onExposureLock?(locking)
        }
    }

    func setExposureBias(_ ev: Float) {
        sessionQueue.async { [self] in
            guard ev.isFinite else { return }
            currentBias = ev
            applyTotalBias()
        }
    }

    // MARK: - 白平衡

    func setWhiteBalance(_ wb: DeviceWhiteBalance) {
        sessionQueue.async { [self] in
            if wb != .lockCurrent { lockedTT = nil }
            deviceWB = wb
            guard let device = deviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            applyWhiteBalance(to: device, switchingLens: false)
            device.unlockForConfiguration()
        }
    }

    /// 白平衡交接结束：交还连续自动白平衡（只在仍是当前镜头、仍是自动模式时）。在 sessionQueue 上调用。
    private func resumeAutoWhiteBalance(_ device: AVCaptureDevice, generation: Int) {
        guard generation == wbGeneration else { return }
        guard device === deviceInput?.device, deviceWB == .auto,
              device.whiteBalanceMode == .locked,
              device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
        do {
            try device.lockForConfiguration()
        } catch {
            return
        }
        device.whiteBalanceMode = .continuousAutoWhiteBalance
        device.unlockForConfiguration()
    }

    /// 设备必须已经 lockForConfiguration。
    private func applyWhiteBalance(to device: AVCaptureDevice, switchingLens: Bool) {
        wbGeneration &+= 1
        let generation = wbGeneration
        func auto() {
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance),
               device.whiteBalanceMode != .continuousAutoWhiteBalance {
                device.whiteBalanceMode = .continuousAutoWhiteBalance
            }
        }
        func lock(_ t: Float, _ tint: Float) -> Bool {
            guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported else { return false }
            device.setWhiteBalanceModeLocked(with: device.clampedGains(temperature: t, tint: tint), completionHandler: nil)
            return true
        }
        switch deviceWB {
        case .auto:
            // 换镜头：每颗镜头的系统自动白平衡各算各的，新镜头会从它上次停下时的旧状态慢慢追，
            // 换完镜头颜色先偏一下再漂回来。这里先把新镜头锁在旧镜头刚测得的同一光源上
            // （色温/色调按新镜头自己的校准换算成增益），生效后立刻交还连续自动白平衡，从这个起点继续跟随场景。
            if switchingLens, let tt = wbHandoff, device.isLockingWhiteBalanceWithCustomDeviceGainsSupported {
                wbHandoff = nil
                preview.setSceneKelvin(tt.temperature, lens: LensKind.forDevice(device))
                device.setWhiteBalanceModeLocked(with: device.clampedGains(temperature: tt.temperature, tint: tt.tint)) {
                    [weak self, weak device] _ in
                    guard let self, let device else { return }
                    self.sessionQueue.async { self.resumeAutoWhiteBalance(device, generation: generation) }
                }
                // 保险：万一迟迟没有生效回调，1 秒后也交还自动
                sessionQueue.asyncAfter(deadline: .now() + 1.0) { [weak self, weak device] in
                    guard let self, let device else { return }
                    self.resumeAutoWhiteBalance(device, generation: generation)
                }
            } else {
                auto()
            }
        case .lockCurrent:
            if let tt = lockedTT {
                // 换镜头：新镜头用锁定时记下的色温/色调
                if !lock(tt.temperature, tt.tint) { auto() }
            } else if !switchingLens, device.isWhiteBalanceModeSupported(.locked) {
                lockedTT = device.currentTemperatureAndTint
                device.whiteBalanceMode = .locked   // 锁在当前增益上，画面不会跳
            } else {
                auto()
            }
        case .kelvin(let t, let tint):
            if !lock(t, tint) {
                auto()
                onNotice?("这颗镜头不支持手动白平衡，已改回自动。")
            }
        }
    }

    // MARK: - 拍摄

    func capture(context requested: CaptureContext) {
        sessionQueue.async { [self] in
            guard let raw = rawFormat, session.isRunning else {
                onRAW?(.failure(CaptureError.rawUnavailable))
                return
            }
            // 按快门与测光切换共用串行队列。界面上的点测光标志可能还没收到回调。
            guard let meter = metering, meter.lens == requested.lens.physical else {
                onRAW?(.failure(CaptureError.rawUnavailable))
                return
            }
            var context = requested
            context.settings.autoBrightness = false
            context.settings.hardwareExposure = true
            context.settings.cameraMetered = meter.learnsCalibration
            context.settings.protectBrightAreas = meter.protect
            context.settings.captureOffset = meter.reserve
            context.biasEV = meter.userEV
            if pendingBias == nil, !manualPending, context.chartCalibration || meter.learnsCalibration,
               let sample = preview.calibrationSample(for: meter, crop: context.crop, aspect: context.settings.aspect),
               sample.exposure.follows(firstBiasedFrame), sample.exposure.follows(firstManualFrame) {
                context.calibrationSample = sample
            }
            // Bayer 模式：只拍单帧 Bayer RAW，不请求处理后的照片，因此不会触发 Deep Fusion / Smart HDR 等多帧合成。
            // ProRAW 模式：先用 .speed（系统处理最少）；若这台手机因此只给 1200 万，之后改用最高画质优先级（会多帧合成）。
            let settings = lensStabilizedSettings(raw: raw) ?? AVCapturePhotoSettings(rawPixelFormatType: raw)
            let maxDims = photoOutput.maxPhotoDimensions
            if maxDims.width > 0 && maxDims.height > 0 {
                settings.maxPhotoDimensions = maxDims
            }
            // .speed 要求照片输出遵循设备设定的手动/锁定曝光。
            let exposureMustBeHonored = meter.mode == .manual || meter.mode == .locked
            let triedLowProcessing = proRAW48Active && !proRAWNeedsQuality && !exposureMustBeHonored
            if proRAW48Active && proRAWNeedsQuality && !exposureMustBeHonored {
                settings.photoQualityPrioritization = photoOutput.maxPhotoQualityPrioritization
            } else {
                settings.photoQualityPrioritization = .speed
            }
            if photoOutput.supportedFlashModes.contains(.off) {
                settings.flashMode = .off
            }
            if let connection = photoOutput.connection(with: .video), let rc = rotationCoordinator {
                let angle = rc.videoRotationAngleForHorizonLevelCapture
                if connection.isVideoRotationAngleSupported(angle) {
                    connection.videoRotationAngle = angle
                }
            }

            let id = settings.uniqueID
            let usesLensOIS = settings is AVCapturePhotoBracketSettings
            let delegate = PhotoCaptureDelegate(
                context: context,
                willCapture: { [weak self] in self?.onShutter?() },
                completion: { [weak self] result in
                    guard let self else { return }
                    if usesLensOIS { UserDefaults.standard.set(false, forKey: Self.lensOISPendingKey) }
                    self.sessionQueue.async { self.inFlight[id] = nil }
                    self.onRAW?(result)
                }
            )
            if triedLowProcessing || (proRAW48Active && exposureMustBeHonored) {
                delegate.onRAWDimensions = { [weak self] dims in
                    guard let self else { return }
                    let pixels = Int(dims.width) * Int(dims.height)
                    guard pixels > 0, pixels < 40_000_000 else { return }
                    if exposureMustBeHonored {
                        self.onNotice?("手动或锁定曝光已保留。本次 ProRAW 未达到 4800 万像素。")
                        return
                    }
                    self.sessionQueue.async {
                        self.proRAWNeedsQuality = true
                        UserDefaults.standard.set(true, forKey: "proRAW48NeedsQuality")
                    }
                    self.onNotice?("这张 ProRAW 在“最少处理”模式下只有 1200 万像素（系统限制）。之后的 ProRAW 会自动改用系统要求的最高画质模式来拿到 4800 万，这个模式会多帧合成。")
                }
            }
            inFlight[id] = delegate
            if usesLensOIS { UserDefaults.standard.set(true, forKey: Self.lensOISPendingKey) }
            readiness.startTrackingCaptureRequest(using: settings)
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    /// 光学防抖：苹果的“自动防抖”（isAutoStillImageStabilizationEnabled）拍 RAW 时是关的——文档原话：
    /// “RAW 按定义不做处理，而防抖包含处理”，它包含数码防抖，可能也包含光学防抖。
    /// 苹果另有一个明确只管光学防抖的开关：包围曝光的 isLensStabilizationEnabled
    /// （“在整个包围曝光期间用光学防抖稳住镜头，抵消手抖”），支持 RAW。
    /// 所以有光学防抖的镜头（主摄、长焦）把一张照片当成“只有一张的包围曝光”来拍：曝光和平时完全一样
    /// （自动曝光用当前的补偿，手动曝光用当前的快门和 ISO），仍是单帧 Bayer RAW，不做任何图像处理，画质不变。
    /// 镜头不支持（超广角没有光学防抖）、ProRAW、曝光被锁定时返回 nil，照常拍。
    private static let lensOISPendingKey = "lensOISCapturePending"
    private static let lensOISDisabledKey = "lensOISCaptureDisabled"

    private func lensStabilizedSettings(raw: OSType) -> AVCapturePhotoSettings? {
        guard !proRAW48Active, !AVCapturePhotoOutput.isAppleProRAWPixelFormat(raw),
              !UserDefaults.standard.bool(forKey: Self.lensOISDisabledKey),
              photoOutput.isLensStabilizationDuringBracketedCaptureSupported,
              photoOutput.maxBracketedCapturePhotoCount >= 1,
              photoOutput.availableRawPhotoPixelFormatTypes.contains(raw),
              let device = deviceInput?.device else { return nil }
        let one: AVCaptureBracketedStillImageSettings
        switch device.exposureMode {
        case .custom:
            one = AVCaptureManualExposureBracketedStillImageSettings.manualExposureSettings(
                exposureDuration: AVCaptureDevice.currentExposureDuration, iso: AVCaptureDevice.currentISO)
        case .continuousAutoExposure, .autoExpose:
            one = AVCaptureAutoExposureBracketedStillImageSettings.autoExposureSettings(
                exposureTargetBias: AVCaptureDevice.currentExposureTargetBias)
        default:
            return nil
        }
        let s = AVCapturePhotoBracketSettings(rawPixelFormatType: raw, processedFormat: nil, bracketedSettings: [one])
        s.isLensStabilizationEnabled = true
        return s
    }

    // MARK: - 取景帧

    private func reportSwitchTimingIfNeeded(_ device: AVCaptureDevice?) {
        switchTimingLock.lock()
        guard let t0 = switchStartedAt, let device, device === switchTarget else {
            switchTimingLock.unlock()
            return
        }
        switchStartedAt = nil
        let config = switchConfigMS
        switchTimingLock.unlock()
        onLensTiming?(config, Int((CACurrentMediaTime() - t0) * 1000))
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        // 光线档位：log2(ISO × 快门) + 相机已经“不够亮”的程度。越暗越大。用于取景框的暗处曝光修正。
        var key: Float?
        if let device = (connection.inputPorts.first?.input as? AVCaptureDeviceInput)?.device {
            let t = Float(CMTimeGetSeconds(device.exposureDuration))
            if t > 0, device.iso > 0 {
                key = log2f(device.iso * t) - min(0, device.exposureTargetOffset)
            }
        }
        // 这一帧实际的 ISO 和快门（帧自带的 Exif，和画面严格对应；没有时退回设备当前值）
        let device = (connection.inputPorts.first?.input as? AVCaptureDeviceInput)?.device
        reportSwitchTimingIfNeeded(device)
        var frameISO: Float = 0, frameTime: Float = 0
        var meteringSample: MeteringSample?
        if let exif = CMGetAttachment(sampleBuffer, key: kCGImagePropertyExifDictionary,
                                      attachmentModeOut: nil) as? [String: Any],
           let t = (exif[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.floatValue,
           let iso = (exif[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber])?.first?.floatValue,
           t > 0, iso > 0 {
            frameISO = iso
            frameTime = t
            // 曝光完成回调使用物理设备时钟，视频 PTS 使用会话时钟。
            let deviceTime: Double?
            if let clock = connection.inputPorts.first?.clock,
               let sessionClock = session.synchronizationClock {
                let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
                deviceTime = sessionClock.convertTime(pts, to: clock).seconds
            } else {
                deviceTime = nil
            }
            meteringSample = MeteringSample(iso: iso, seconds: Double(t), deviceTime: deviceTime)
        } else if let device {
            frameISO = device.iso
            frameTime = Float(CMTimeGetSeconds(device.exposureDuration))
        }
        let frameExposure: Float? = frameISO > 0 && frameTime > 0 ? frameISO * frameTime : nil
        // 前置的取景视频已经由系统转成竖屏（见 configureConnections），后置还是传感器原始方向
        let upright = abs(connection.videoRotationAngle - 90) < 1
        preview.process(pixelBuffer: pixelBuffer, exposureKey: key,
                        frameISO: frameISO > 0 ? frameISO : nil, source: device.map { ObjectIdentifier($0).hashValue } ?? 0,
                        upright: upright, lens: device.map { LensKind.forDevice($0) }, meteringSample: meteringSample)

        let now = ProcessInfo.processInfo.systemUptime
        if now - lastMeterTick >= 0.2 {
            lastMeterTick = now
            sessionQueue.async { [weak self] in self?.meterTick() }
        }
        // 界面上的实时读数（不需要每帧刷新）
        if frameExposure != nil, now - lastReadout >= 0.25, let cb = onExposureReadout {
            lastReadout = now
            cb(frameISO, frameTime, device?.lensAperture ?? 0)
        }
    }
}
