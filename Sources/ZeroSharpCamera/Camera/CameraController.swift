import AVFoundation
import CoreImage
import Foundation

/// 相机会话：镜头探测、格式选择、关闭系统 HDR / 局部色调映射 / 防抖、Bayer RAW 拍摄、对焦测光。
/// 所有 AVCaptureSession 操作都在 sessionQueue 上串行执行。
final class CameraController: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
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
    /// 当前实际使用的是 ProRAW（只有主摄、且设备支持时才会是 true）
    private var proRAWActive = false
    /// ProRAW 先用“最少处理”优先级（.speed）拍：系统多帧合成最少。
    /// 如果这台手机在 .speed 下只给 1200 万，就记住，之后改用系统要求的最高画质优先级。
    private var proRAWNeedsQuality = UserDefaults.standard.bool(forKey: "proRAW48NeedsQuality")
    /// 白平衡（只在 sessionQueue 访问）
    private var deviceWB: DeviceWhiteBalance = .auto
    /// “锁定”时记下的色温/色调：换镜头时用它，让新镜头保持同样的白平衡
    private var lockedTT: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?
    /// 只在视频队列访问
    private var wbInfoCounter = 0

    var onReady: (@Sendable ([LensOption], ClosedRange<Float>, LensKind) -> Void)?
    var onLensChanged: (@Sendable (LensKind, Bool, ClosedRange<Float>) -> Void)?
    var onError: (@Sendable (String) -> Void)?
    var onShutter: (@Sendable () -> Void)?
    var onRAW: (@Sendable (Result<CapturedRAW, Error>) -> Void)?
    /// 当前拍摄格式：(是否 ProRAW, 照片像素数)
    var onCaptureInfo: (@Sendable (Bool, Int) -> Void)?
    /// 需要告诉用户的提示
    var onNotice: (@Sendable (String) -> Void)?
    /// 相机当前的白平衡（色温 K、色调），约每半秒一次
    var onWhiteBalanceInfo: (@Sendable (Float, Float) -> Void)?

    init(preview: PreviewProcessor) {
        self.preview = preview
        super.init()
    }

    // MARK: - 启动 / 停止

    func start() {
        sessionQueue.async { [self] in
            if !isConfigured { configureSession() }
            if isConfigured && !session.isRunning { session.startRunning() }
        }
    }

    /// 切换“主摄 4800 万 ProRAW”。只影响主摄（1x / 2x）；超广角和长焦本来就是 1200 万，继续用单帧 Bayer RAW。
    func setProRAW48(_ on: Bool) {
        sessionQueue.async { [self] in
            guard proRAWPreferred != on else { return }
            proRAWPreferred = on
            guard isConfigured, let device = deviceInput?.device, device.deviceType == .builtInWideAngleCamera else { return }
            preview.mailbox.clear()
            _ = attach(device: device)
        }
    }

    func stop() {
        sessionQueue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
    }

    private func configureSession() {
        session.beginConfiguration()
        // 不让会话自动把色彩空间改成 P3 / HLG，我们自己指定 sRGB
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }

        // 允许“最高画质”优先级：4800 万 ProRAW 需要它（Apple 开发者论坛的实测结论）。
        // 单帧 Bayer RAW 拍摄时每张照片仍然用 .speed，不受影响。
        photoOutput.maxPhotoQualityPrioritization = .quality

        guard session.canAddOutput(photoOutput) else {
            session.commitConfiguration()
            onError?("无法添加拍照输出。")
            return
        }
        session.addOutput(photoOutput)

        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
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
                    options.append(LensOption(kind: .ultraWide, label: "0.5"))
                case .wide:
                    options.append(LensOption(kind: .wide, label: "1"))
                    options.append(LensOption(kind: .wide2x, label: "2"))
                case .tele:
                    options.append(LensOption(kind: .tele, label: teleLabel))
                case .wide2x:
                    break
                }
            }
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
        activeLens = startKind
        isConfigured = true
        onReady?(options.sorted { $0.kind.order < $1.kind.order }, biasRange(startDevice), startKind)
    }

    private func biasRange(_ device: AVCaptureDevice) -> ClosedRange<Float> {
        let lo = max(device.minExposureTargetBias, -3)
        let hi = min(device.maxExposureTargetBias, 3)
        return lo < hi ? lo...hi : -2...2
    }

    /// 长焦是 3x 还是 5x：用三摄虚拟设备的切换倍率推算
    private static func teleLabel() -> String {
        if let triple = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back) {
            let f = triple.virtualDeviceSwitchOverVideoZoomFactors.map { $0.doubleValue }
            if f.count >= 2, f[0] > 0 {
                let r = f[1] / f[0]
                if abs(r - r.rounded()) < 0.08 { return "\(Int(r.rounded()))" }
                return String(format: "%.1f", r)
            }
        }
        return "3"
    }

    // MARK: - 设备与格式

    /// 把设备接到会话上，选格式，关闭系统算法，确认 Bayer RAW 可用。
    private func attach(device: AVCaptureDevice) -> Bool {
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
        session.commitConfiguration()

        let want48 = proRAWPreferred && device.deviceType == .builtInWideAngleCamera
        let cacheKey = device.uniqueID + (want48 ? "|48" : "|12")
        var ok = false
        if let cached = chosenFormats[cacheKey] {
            apply(format: cached, to: device)
            ok = refreshRAWFormat()
        }
        if !ok {
            // 优先选择：8 位 SDR（非 10 位 HDR 视频格式）、支持 sRGB、4:3、支持 1200 万像素拍照的格式
            // （ProRAW 模式下改为优先支持 4800 万的格式），并逐个确认 RAW 真的可用
            for format in Self.rankedFormats(for: device, want48: want48).prefix(6) {
                apply(format: format, to: device)
                if refreshRAWFormat() {
                    chosenFormats[cacheKey] = format
                    ok = true
                    break
                }
            }
        }
        if !ok {
            // 退回系统 .photo 预设
            session.beginConfiguration()
            if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
            session.commitConfiguration()
            configureLocked(device)
            ok = refreshRAWFormat()
        }

        if ok {
            if let c = videoOutput.connection(with: .video), c.isVideoStabilizationSupported {
                c.preferredVideoStabilizationMode = .off   // 关闭防抖：避免取景画面被裁切
            }
            // 旋转协调器：拍摄时读取“水平拍摄角度”，写入照片方向（Apple 的 AVCam 示例也在非主线程创建）
            rotationCoordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        }
        return ok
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

        if f.supportedColorSpaces.contains(.sRGB) {
            device.activeColorSpace = .sRGB   // 不使用 P3 / HLG / Apple Log
        }
        // 必须先关掉“自动调整”，才能手动设置 isVideoHDREnabled，否则会抛异常
        device.automaticallyAdjustsVideoHDREnabled = false
        if f.isVideoHDRSupported {
            device.isVideoHDREnabled = false
        }
        // ⚠️ 关于 isGlobalToneMappingEnabled（与需求原文不同，这里设为 true，原因如下）：
        // Apple 文档：默认值 false 表示“不同像素可以使用不同的色调曲线”，也就是局部色调映射；
        // 设为 true 才是“整幅画面用同一条全局色调曲线”。我们的目标是去掉局部色调映射，
        // 所以在格式支持时把它打开（true）。如果设为 false，等于保留系统默认的局部色调映射。
        if f.isGlobalToneMappingSupported {
            device.isGlobalToneMappingEnabled = true
        }
        if f.videoSupportedFrameRateRanges.contains(where: { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }) {
            device.activeVideoMinFrameDuration = CMTime(value: 1, timescale: 30)
        }
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        applyWhiteBalance(to: device, switchingLens: true)
        let bias = min(max(currentBias, device.minExposureTargetBias), device.maxExposureTargetBias)
        device.setExposureTargetBias(bias, completionHandler: nil)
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

        let useProRAW = proRAWPreferred && device.deviceType == .builtInWideAngleCamera
            && big != nil && photoOutput.isAppleProRAWSupported
        if photoOutput.isAppleProRAWEnabled != useProRAW {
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
        guard let raw = rawFormat else { return false }
        proRAWActive = AVCapturePhotoOutput.isAppleProRAWPixelFormat(raw)

        // 照片尺寸：必须从当前格式支持的列表里选，否则系统会抛异常
        let target: CMVideoDimensions?
        if proRAWActive {
            target = big
        } else {
            target = dims.min { abs(area($0) - 12_000_000) < abs(area($1) - 12_000_000) }
        }
        if let target {
            photoOutput.maxPhotoDimensions = target
        }
        onCaptureInfo?(proRAWActive, area(photoOutput.maxPhotoDimensions))
        return true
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
            scored.append((f, score))
        }
        return scored.sorted { $0.score > $1.score }.map { $0.format }
    }

    // MARK: - 镜头切换

    func select(lens: LensKind) {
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
            preview.mailbox.clear()
            if attach(device: device) {
                activeLens = lens
                preview.resetAutoExposure()
                onLensChanged?(lens, true, biasRange(device))
            } else {
                if let back = devices[current] { _ = attach(device: back) }
                let range = deviceInput.map { biasRange($0.device) } ?? -2...2
                onLensChanged?(activeLens, false, range)
            }
        }
    }

    // MARK: - 对焦 / 测光 / 曝光补偿

    /// devicePoint：设备坐标（0…1，横屏传感器方向）
    func focus(at devicePoint: CGPoint) {
        sessionQueue.async { [self] in
            guard let device = deviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
            } catch {
                return
            }
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = devicePoint
                if device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                } else if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                }
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = devicePoint
                if device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }
            }
            device.unlockForConfiguration()
        }
    }

    func setExposureBias(_ ev: Float) {
        sessionQueue.async { [self] in
            currentBias = ev
            guard let device = deviceInput?.device else { return }
            do {
                try device.lockForConfiguration()
                let b = min(max(ev, device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(b, completionHandler: nil)
                device.unlockForConfiguration()
            } catch {}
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

    /// 设备必须已经 lockForConfiguration。
    private func applyWhiteBalance(to device: AVCaptureDevice, switchingLens: Bool) {
        func auto() {
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) {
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
            auto()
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

    func capture(context: CaptureContext) {
        sessionQueue.async { [self] in
            guard let raw = rawFormat, session.isRunning else {
                onRAW?(.failure(CaptureError.rawUnavailable))
                return
            }
            // Bayer 模式：只拍单帧 Bayer RAW，不请求处理后的照片，因此不会触发 Deep Fusion / Smart HDR 等多帧合成。
            // ProRAW 模式：先用 .speed（系统处理最少）；若这台手机因此只给 1200 万，之后改用最高画质优先级（会多帧合成）。
            let settings = AVCapturePhotoSettings(rawPixelFormatType: raw)
            let maxDims = photoOutput.maxPhotoDimensions
            if maxDims.width > 0 && maxDims.height > 0 {
                settings.maxPhotoDimensions = maxDims
            }
            let triedLowProcessing = proRAWActive && !proRAWNeedsQuality
            if proRAWActive && proRAWNeedsQuality {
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
            let delegate = PhotoCaptureDelegate(
                context: context,
                willCapture: { [weak self] in self?.onShutter?() },
                completion: { [weak self] result in
                    guard let self else { return }
                    self.sessionQueue.async { self.inFlight[id] = nil }
                    self.onRAW?(result)
                }
            )
            if triedLowProcessing {
                delegate.onRAWDimensions = { [weak self] dims in
                    guard let self else { return }
                    let pixels = Int(dims.width) * Int(dims.height)
                    guard pixels > 0, pixels < 40_000_000 else { return }
                    self.sessionQueue.async {
                        self.proRAWNeedsQuality = true
                        UserDefaults.standard.set(true, forKey: "proRAW48NeedsQuality")
                    }
                    self.onNotice?("这张 ProRAW 在“最少处理”模式下只有 1200 万像素（系统限制）。之后的 ProRAW 会自动改用系统要求的最高画质模式来拿到 4800 万，这个模式会多帧合成。")
                }
            }
            inFlight[id] = delegate
            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    // MARK: - 取景帧

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        preview.process(pixelBuffer: pixelBuffer)

        // 约每半秒报告一次相机当前的白平衡（色温），显示在白平衡面板上
        wbInfoCounter &+= 1
        if wbInfoCounter % 15 == 0, let cb = onWhiteBalanceInfo,
           let device = (connection.inputPorts.first?.input as? AVCaptureDeviceInput)?.device {
            let tt = device.currentTemperatureAndTint
            if tt.temperature.isFinite && tt.tint.isFinite {
                cb(tt.temperature, tt.tint)
            }
        }
    }
}
