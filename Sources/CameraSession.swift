import AVFoundation
import CoreImage
import Foundation
import UIKit

final class CameraSession: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let photo = AVCapturePhotoOutput()
    private let video = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "camera.session", qos: .userInitiated)
    private let developQueue = DispatchQueue(label: "camera.develop", qos: .userInitiated)
    private let imaging = Imaging()
    let preview = PreviewSurface()
    private var input: AVCaptureDeviceInput?
    private var lens = Lens.wide
    private var settings = RenderSettings()
    private var meter = MeterMode.continuous
    private var correction = HighlightMeter()
    private var calibration = FinderCalibration.load()
    private var finderQuantiles: [Float]?
    private var ev: Float = 0
    private var pendingMeter: (MeterMode, Float)?
    private var whiteBalanceDirty = false
    private var lockedNeutral: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues?
    private var effectiveBias: Float?
    private var captures: [Int64: PhotoRequest] = [:]
    private var developing = 0
    private var proRAW = false
    private var triedBayerFormat = false
    private var standardFormats: [String: AVCaptureDevice.Format] = [:]
    private var biasRequest = UUID()
    private var meteringApplyTime: CMTime = .invalid
    private var epochStart: CMTime = .invalid
    private var lastSample = -Double.infinity
    private var lastFrame = -Double.infinity
    private var lastPoint = CGPoint(x: 0.5, y: 0.5)
    private var desiredRunning = false
    private var observations: [NSObjectProtocol] = []
    var onInterruption: ((String?) -> Void)?
    var onFormat: ((String) -> Void)?
    var onShutter: (() -> Void)?
    var onStatus: ((String) -> Void)?
    var onStats: (([Float], String) -> Void)?
    var onResult: ((Result<SavedCapture, Error>) -> Void)?

    private static let availableLenses = Lens.allCases.filter { device(for: $0) != nil }
    var lenses: [Lens] { Self.availableLenses }

    private static func device(for lens: Lens) -> AVCaptureDevice? {
        AVCaptureDevice.default(lens.kind, for: .video, position: lens.position)
    }

    override init() {
        super.init()
        session.automaticallyConfiguresCaptureDeviceForWideColor = false
        let center = NotificationCenter.default
        observations = [
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { [weak self] note in
                let value = (note.userInfo?[AVCaptureSessionInterruptionReasonKey] as? NSNumber)?.intValue
                let reason = value.flatMap(AVCaptureSession.InterruptionReason.init(rawValue:))
                self?.queue.async { self?.reportInterruption(reason) }
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { [weak self] _ in
                self?.queue.async {
                    self?.publishInterruption(nil)
                    self?.resume()
                }
            },
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError
                self?.queue.async {
                    if error?.code == .mediaServicesWereReset { self?.resume() }
                    else { self?.report(error?.localizedDescription ?? "相机会话发生错误") }
                }
            }
        ]
    }

    private func reportInterruption(_ reason: AVCaptureSession.InterruptionReason?) {
        guard desiredRunning, session.isInterrupted else { return }
        switch reason {
        case .videoDeviceInUseByAnotherClient:
            publishInterruption("相机正被其他应用占用")
        case .videoDeviceNotAvailableInBackground:
            publishInterruption("相机在后台暂停")
        case .videoDeviceNotAvailableDueToSystemPressure:
            publishInterruption("系统负载过高，相机已暂停")
        default:
            publishInterruption("取景已暂停，等待相机恢复")
        }
    }

    private func publishInterruption(_ description: String?) {
        DispatchQueue.main.async { [weak self] in self?.onInterruption?(description) }
    }

    deinit { observations.forEach { NotificationCenter.default.removeObserver($0) } }

    func start() {
        queue.async {
            self.desiredRunning = true
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: self.resume()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    self.queue.async {
                        if granted { self.resume() }
                        else { self.report(CameraError.denied.localizedDescription) }
                    }
                }
            default: self.report(CameraError.denied.localizedDescription)
            }
        }
    }

    func stop() {
        queue.async {
            self.desiredRunning = false
            self.publishInterruption(nil)
            if self.session.isRunning { self.session.stopRunning() }
        }
    }

    private func resume() {
        guard desiredRunning, !session.isInterrupted else { return }
        publishInterruption(nil)
        do {
            if input == nil { try configure(.wide) }
            if !session.isRunning {
                session.startRunning()
                setEpoch()
            }
            announceFormat()
        } catch { report(error.localizedDescription) }
    }

    func select(_ newLens: Lens, completion: @escaping (Bool) -> Void) {
        queue.async {
            do {
                guard self.captures.isEmpty, self.desiredRunning else { throw CameraError.busy }
                try self.configure(newLens)
                self.announceFormat()
                DispatchQueue.main.async { completion(true) }
            } catch {
                self.report(error.localizedDescription)
                DispatchQueue.main.async { completion(false) }
            }
        }
    }

    private func configure(_ target: Lens) throws {
        if input != nil, target.kind == lens.kind, target.position == lens.position {
            lens = target
            settings.zoom = target == .crop ? 2 : 1
            return
        }

        guard let device = Self.device(for: target) else { throw CameraError.noCamera }
        let next = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        let previous = input
        if let previous { session.removeInput(previous) }
        guard session.canAddInput(next) else {
            if let previous, session.canAddInput(previous) { session.addInput(previous) }
            session.commitConfiguration()
            throw CameraError.lens
        }
        session.addInput(next)
        if session.canSetSessionPreset(.photo) { session.sessionPreset = .photo }
        if session.outputs.isEmpty {
            guard session.canAddOutput(photo), session.canAddOutput(video) else {
                session.removeInput(next)
                session.commitConfiguration()
                throw CameraError.noCamera
            }
            session.addOutput(photo)
            session.addOutput(video)
            video.automaticallyConfiguresOutputBufferDimensions = false
            video.deliversPreviewSizedOutputBuffers = true
            video.alwaysDiscardsLateVideoFrames = true
            video.setSampleBufferDelegate(self, queue: queue)
        }
        input = next
        triedBayerFormat = false
        lens = target
        settings.zoom = target == .crop ? 2 : 1
        if case .spot = meter { meter = .continuous }
        if case .locked = meter { meter = .continuous }
        correction = HighlightMeter()
        finderQuantiles = nil
        effectiveBias = nil
        withDevice { device in
            if let cached = self.standardFormats[device.uniqueID], !self.proRAW || target != .wide {
                device.activeFormat = cached
            }
        }
        configureOutput()
        session.commitConfiguration()
        if let connection = video.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        if let connection = photo.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(90) { connection.videoRotationAngle = 90 }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
        _ = resolveBayerFormat()
        restoreDeviceControls(resetFocus: true)
        if rawType() != nil && !photo.isAppleProRAWEnabled {
            standardFormats[device.uniqueID] = device.activeFormat
        }
    }

    private func restoreDeviceControls(resetFocus: Bool = false) {
        effectiveBias = nil
        setEpoch()
        withDevice { device in
            device.automaticallyAdjustsVideoHDREnabled = false
            if device.isVideoHDREnabled { device.isVideoHDREnabled = false }
            if device.activeFormat.supportedColorSpaces.contains(.sRGB) { device.activeColorSpace = .sRGB }
            if self.lens == .ultra, device.isGeometricDistortionCorrectionSupported {
                device.isGeometricDistortionCorrectionEnabled = true
            }
            if device.activeFormat.isGlobalToneMappingSupported { device.isGlobalToneMappingEnabled = false }
            if resetFocus {
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
                if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
            }
            self.applyWhiteBalance(device)
            self.applyMeter(device)
        }
    }

    private func configureOutput() {
        guard let device = input?.device else { return }
        let dimensions = device.activeFormat.supportedMaxPhotoDimensions
        let high = dimensions.max { Self.area($0) < Self.area($1) }
        let usePro = proRAW && lens == .wide && (high.map(Self.area) ?? 0) >= 40_000_000 && photo.isAppleProRAWSupported
        if photo.isAppleProRAWEnabled != usePro { photo.isAppleProRAWEnabled = usePro }
        photo.maxPhotoQualityPrioritization = usePro ? .quality : .speed
        if photo.isZeroShutterLagSupported { photo.isZeroShutterLagEnabled = false }
        let standard = dimensions.min { abs(Self.area($0) - 12_000_000) < abs(Self.area($1) - 12_000_000) }
        if let size = usePro ? high : standard { photo.maxPhotoDimensions = size }
    }

    private static func area(_ size: CMVideoDimensions) -> Int { Int(size.width) * Int(size.height) }

    private func rawType() -> OSType? {
        let available = photo.availableRawPhotoPixelFormatTypes
        if photo.isAppleProRAWEnabled {
            return available.first(where: AVCapturePhotoOutput.isAppleProRAWPixelFormat)
        }
        return available.first(where: AVCapturePhotoOutput.isBayerRAWPixelFormat)
    }

    private func formatLabel() -> String {
        if photo.isAppleProRAWEnabled, rawType() != nil { return "Apple ProRAW · 48MP 请求" }
        if rawType() != nil { return "Bayer RAW · 单帧" }
        return "系统图像"
    }

    private func announceFormat() {
        let label = formatLabel()
        DispatchQueue.main.async { [weak self] in self?.onFormat?(label) }
    }

    // The photo preset may select a video format that exposes no Bayer RAW
    // on a physical rear camera. Look for a compatible 4:3 format once per attach.
    private func resolveBayerFormat() -> OSType? {
        if let raw = rawType() { return raw }
        guard !photo.isAppleProRAWEnabled, lens != .front, !triedBayerFormat, let device = input?.device else {
            return nil
        }
        triedBayerFormat = true
        let original = device.activeFormat
        let formats = device.formats.filter { format in
            let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return format !== original && dimensions.width * 3 == dimensions.height * 4 &&
                format.supportedColorSpaces.contains(.sRGB) &&
                format.supportedMaxPhotoDimensions.contains { Self.area($0) >= 11_000_000 } &&
                format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= 30 && $0.maxFrameRate >= 30 }
        }.sorted {
            let a = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
            let b = CMVideoFormatDescriptionGetDimensions($1.formatDescription)
            return abs(Int(a.width) - 1920) < abs(Int(b.width) - 1920)
        }

        for format in formats.prefix(2) {
            changeFormat(format)
            if let raw = rawType() {
                standardFormats[device.uniqueID] = format
                return raw
            }
        }
        if device.activeFormat !== original { changeFormat(original) }
        return rawType()
    }

    private func changeFormat(_ format: AVCaptureDevice.Format) {
        session.beginConfiguration()
        withDevice { device in device.activeFormat = format }
        configureOutput()
        session.commitConfiguration()
    }

    func setProRAW(_ enabled: Bool, completion: @escaping (Bool) -> Void) {
        queue.async {
            guard self.captures.isEmpty, self.input != nil, !enabled || self.lens == .wide else {
                self.report(CameraError.proRAW.localizedDescription)
                DispatchQueue.main.async { completion(false) }
                return
            }
            self.proRAW = enabled
            self.session.beginConfiguration()
            if self.input != nil {
                self.withDevice { device in
                    if enabled {
                        if !device.activeFormat.supportedMaxPhotoDimensions.contains(where: { Self.area($0) >= 40_000_000 }),
                           let candidate = self.fullResolutionFormat(on: device) {
                            device.activeFormat = candidate
                        }
                    } else if let standard = self.standardFormats[device.uniqueID] {
                        device.activeFormat = standard
                    }
                }
            }
            self.configureOutput()
            self.session.commitConfiguration()
            let supported = !enabled || (self.photo.isAppleProRAWEnabled && self.rawType() != nil)
            if !supported {
                self.proRAW = false
                self.session.beginConfiguration()
                self.withDevice { device in
                    if let standard = self.standardFormats[device.uniqueID] { device.activeFormat = standard }
                }
                self.configureOutput()
                self.session.commitConfiguration()
            }
            _ = self.resolveBayerFormat()
            self.restoreDeviceControls()
            self.announceFormat()
            if !supported { self.report(CameraError.proRAW.localizedDescription) }
            DispatchQueue.main.async { completion(supported) }
        }
    }

    private func fullResolutionFormat(on device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { format in
            format.supportedMaxPhotoDimensions.contains { Self.area($0) >= 40_000_000 } &&
            format.supportedColorSpaces.contains(.sRGB)
        }
        return candidates.min { lhs, rhs in
            func score(_ format: AVCaptureDevice.Format) -> Double {
                let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                let width = Double(size.width), height = max(1, Double(size.height))
                return abs(width / height - 4.0 / 3) * 10 + abs(width - 1920) / 1920
            }
            return score(lhs) < score(rhs)
        }
    }

    func resetFinderCalibration() {
        queue.async { self.calibration.reset() }
    }

    /// 同一传感器（1× 与 2×）共用一条取景曲线；ProRAW 的成片处理不同，单独记。
    private var calibrationKey: String {
        (lens == .crop ? Lens.wide.rawValue : lens.rawValue) + (photo.isAppleProRAWEnabled ? "-proraw" : "")
    }

    func update(_ settings: RenderSettings) {
        queue.async {
            let changedWB = self.settings.whiteBalance != settings.whiteBalance
            self.settings = settings
            if changedWB {
                self.lockedNeutral = nil
                if self.captures.isEmpty { self.withDevice(self.applyWhiteBalance) }
                else { self.whiteBalanceDirty = true }
            }
        }
    }

    func exposure(_ mode: MeterMode, ev: Float) {
        queue.async {
            if self.captures.isEmpty { self.setMeter(mode, ev: ev) }
            else { self.pendingMeter = (mode, ev) }
        }
    }

    private func setMeter(_ mode: MeterMode, ev: Float) {
        if mode != meter {
            correction = HighlightMeter()
            effectiveBias = nil
        }
        meter = mode
        self.ev = ev
        withDevice(applyMeter)
    }

    func focus(at normalized: CGPoint) {
        queue.async {
            guard self.captures.isEmpty else { return }
            self.lastPoint = self.devicePoint(normalized)
            self.withDevice { device in
                if device.isFocusPointOfInterestSupported { device.focusPointOfInterest = self.lastPoint }
                if device.isFocusModeSupported(.autoFocus) { device.focusMode = .autoFocus }
            }
        }
    }

    func focus(position: Float?) {
        queue.async {
            self.withDevice { device in
                if let position, device.isLockingFocusWithCustomLensPositionSupported {
                    device.setFocusModeLocked(lensPosition: position, completionHandler: nil)
                } else if position == nil, device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }
            }
        }
    }

    private func devicePoint(_ point: CGPoint) -> CGPoint {
        let sensor = preview.sensorExtent
        let crop = settings.shape.rect(in: sensor, zoom: settings.zoom)
        let x = (crop.minX + point.x * crop.width) / sensor.width
        let y = (sensor.height - crop.maxY + point.y * crop.height) / sensor.height
        return CGPoint(x: min(1, max(0, y)), y: min(1, max(0, 1 - x)))
    }

    private func applyWhiteBalance(_ device: AVCaptureDevice) {
        switch settings.whiteBalance {
        case .automatic:
            if device.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { device.whiteBalanceMode = .continuousAutoWhiteBalance }
        case .locked:
            if let lockedNeutral { applyNeutral(lockedNeutral, to: device) }
            else if device.isWhiteBalanceModeSupported(.locked) {
                let gains = device.deviceWhiteBalanceGains
                lockedNeutral = device.temperatureAndTintValues(for: gains)
                device.whiteBalanceMode = .locked
            }
        case let .manual(temperature, tint):
            applyNeutral(.init(temperature: temperature, tint: tint), to: device)
        }
    }

    private func applyNeutral(_ neutral: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues,
                              to device: AVCaptureDevice) {
        guard device.isLockingWhiteBalanceWithCustomDeviceGainsSupported,
              neutral.temperature.isFinite, neutral.tint.isFinite else { return }
        let source = device.deviceWhiteBalanceGains(for: neutral)
        func clamp(_ value: Float) -> Float {
            value.isFinite ? min(device.maxWhiteBalanceGain, max(1, value)) : 1
        }
        let gains = AVCaptureDevice.WhiteBalanceGains(redGain: clamp(source.redGain),
                                                     greenGain: clamp(source.greenGain),
                                                     blueGain: clamp(source.blueGain))
        device.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
    }

    private func applyMeter(_ device: AVCaptureDevice) {
        switch meter {
        case .continuous, .spot:
            let point: CGPoint
            if case let .spot(location) = meter { point = devicePoint(location) }
            else { point = CGPoint(x: 0.5, y: 0.5) }
            if device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = point }
            if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
            setEpoch()
            applyBias(device)
        case .locked:
            if device.isExposureModeSupported(.locked) { device.exposureMode = .locked }
        case let .manual(iso, seconds):
            guard device.isExposureModeSupported(.custom) else { return }
            let format = device.activeFormat
            let time = min(format.maxExposureDuration.seconds, max(format.minExposureDuration.seconds, seconds))
            let duration = CMTime(seconds: time, preferredTimescale: 1_000_000)
            let sensitivity = min(format.maxISO, max(format.minISO, iso))
            setEpoch()
            device.setExposureModeCustom(duration: duration, iso: sensitivity) { [weak self] _ in
                self?.queue.async { self?.setEpoch() }
            }
        }
    }

    private func sessionTime() -> CMTime {
        guard let clock = session.synchronizationClock else { return .invalid }
        return CMClockGetTime(clock)
    }

    private func setEpoch() {
        epochStart = sessionTime()
        biasRequest = UUID()
        meteringApplyTime = epochStart
        lastSample = -.infinity
        lastFrame = -.infinity
    }

    private func applyBias(_ device: AVCaptureDevice) {
        let bias = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, ev - correction.reserve))
        guard effectiveBias != bias else { return }
        effectiveBias = bias
        let request = UUID()
        biasRequest = request
        meteringApplyTime = sessionTime()
        device.setExposureTargetBias(bias) { [weak self] _ in
            guard let self else { return }
            self.queue.async {
                guard self.biasRequest == request else { return }
                self.meteringApplyTime = self.sessionTime()
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixel = CMSampleBufferGetImageBuffer(sample), let device = input?.device else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard timestamp.isValid, !epochStart.isValid || CMTimeCompare(timestamp, epochStart) >= 0 else { return }
        let seconds = timestamp.seconds
        let throttled = ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        guard seconds - lastFrame >= (throttled ? 1 / 18.0 : 1 / 31.0) else { return }
        lastFrame = seconds
        let nativeFrame = CIImage(cvPixelBuffer: pixel)
        let source = nativeFrame.extent.width > nativeFrame.extent.height ? nativeFrame.oriented(.right) : nativeFrame
        let cropped = imaging.crop(source, settings: settings)
        // 取景按学到的曲线对齐成片亮度；测光、斑马纹仍用相机原始取景帧。
        let finder = settings.finderCalibration ? imaging.calibrated(cropped, curve: calibration.curve(calibrationKey)) : cropped
        var frame = imaging.render(finder, look: settings.look, tone: .displayReferred, skipGrain: throttled)
        if seconds - lastSample >= 0.22 {
            lastSample = seconds
            let readable = String(format: "ISO %.0f  ·  %@  ·  ƒ/%.1f",
                                  device.iso, Self.shutterLabel(device.exposureDuration.seconds), device.lensAperture)
            let bins: [Float]
            if settings.histogram {
                bins = imaging.sample(frame, protectionEV: 0).bins
            } else {
                bins = []
            }
            DispatchQueue.main.async { [weak self] in self?.onStats?(bins, readable) }
            finderQuantiles = settings.finderCalibration ? imaging.lumaQuantiles(cropped) : nil
            let elapsed = meteringApplyTime.isValid ? CMTimeSubtract(timestamp, meteringApplyTime).seconds : 1
            if meter == .continuous, captures.isEmpty, elapsed > 0.30, !device.isAdjustingExposure {
                let appliedReserve = max(0, ev - device.exposureTargetBias)
                let stats = imaging.sample(cropped, protectionEV: appliedReserve)
                if correction.update(brightFraction: stats.bright, clippingFraction: stats.clipping,
                                     middleFraction: stats.middle, meteredEV100: meteredEV100(device),
                                     observedClipping: stats.observedClipping, observedBright: stats.observedBright,
                                     appliedReserve: appliedReserve) {
                    withDevice(applyBias)
                }
            }
        }
        if settings.zebra || settings.peaking {
            frame = previewOverlay(frame, diagnosticInput: cropped)
        }
        preview.submit(frame, sensor: source.extent, unstyled: finder)
    }

    private func meteredEV100(_ device: AVCaptureDevice) -> Float {
        let exposureTime = device.exposureDuration.seconds
        let f = Double(device.lensAperture)
        let iso = Double(device.iso)
        guard exposureTime.isFinite, exposureTime > 0, f > 0, iso > 0 else { return 12 }
        return Float(log2(f * f / exposureTime * 100 / iso)) + device.exposureTargetBias
    }

    private static func shutterLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds > 0 else { return "—" }
        return seconds >= 0.5 ? String(format: "%.2fs", seconds) : "1/\(Int((1 / seconds).rounded()))s"
    }

    private func previewOverlay(_ image: CIImage, diagnosticInput: CIImage) -> CIImage {
        var result = image
        if settings.zebra { result = PhotoKernels.zebra?.apply(extent: image.extent, arguments: [diagnosticInput, result]) ?? result }
        if settings.peaking {
            let edges = diagnosticInput.applyingFilter("CIEdges", parameters: [kCIInputIntensityKey: 2])
            result = PhotoKernels.peaking?.apply(extent: image.extent, arguments: [edges, result]) ?? result
        }
        return result
    }

    func shoot() {
        queue.async {
            guard !self.session.isInterrupted else {
                self.deliver(.failure(CameraError.interrupted))
                return
            }
            guard self.session.isRunning, self.desiredRunning,
                  self.photo.connection(with: .video)?.isActive == true else {
                let error: CameraError = AVCaptureDevice.authorizationStatus(for: .video) == .denied ? .denied : .notReady
                self.deliver(.failure(error))
                return
            }
            guard self.captures.isEmpty,
                  self.developing < (self.photo.isAppleProRAWEnabled ? 1 : 2) else {
                self.deliver(.failure(CameraError.busy))
                return
            }
            let raw = self.rawType()
            if raw == nil, self.photo.isAppleProRAWEnabled {
                self.deliver(.failure(CameraError.proRAW))
                return
            }
            let request = raw.map { AVCapturePhotoSettings(rawPixelFormatType: $0) } ?? AVCapturePhotoSettings()
            self.announceFormat()
            if raw == nil { self.report("当前镜头使用系统图像拍摄") }
            request.photoQualityPrioritization = self.photo.isAppleProRAWEnabled ? .quality : .speed
            let size = self.photo.maxPhotoDimensions
            if size.width > 0, size.height > 0 { request.maxPhotoDimensions = size }
            let id = request.uniqueID
            var render = self.settings
            // Manual WB has already been requested from the camera. The capture
            // uses the resulting DNG neutral, the same reference used for automatic WB.
            render.whiteBalance = .automatic
            // 只在连续测光下学习：点测光和手动时取景帧与成片的曝光可能不同步。
            let finderSample: (key: String, quantiles: [Float])?
            if raw != nil, self.meter == .continuous, self.lens != .front,
               let quantiles = self.finderQuantiles {
                finderSample = (self.calibrationKey, quantiles)
            } else {
                finderSample = nil
            }
            let delegate = PhotoRequest(willCapture: { [weak self] in
                DispatchQueue.main.async { self?.onShutter?() }
            }) { result in
                self.queue.async {
                    guard self.finishRequest(id) else { return }
                    switch result {
                    case let .failure(error): self.deliver(.failure(error))
                    case let .success(photo):
                        self.developing += 1
                        self.developQueue.async {
                            self.process(photo, render: render)
                            if photo.raw, let finderSample {
                                self.learnFinder(finderSample, dng: photo.bytes, render: render)
                            }
                            self.queue.async { self.developing -= 1 }
                        }
                    }
                }
            }
            self.captures[id] = delegate
            self.photo.capturePhoto(with: request, delegate: delegate)
            self.queue.asyncAfter(deadline: .now() + 15) {
                guard self.captures[id] != nil else { return }
                // Reset the stalled output before admitting another photo. Ignore
                // late delegate completion for this request after the restart.
                self.session.stopRunning()
                guard self.finishRequest(id) else { return }
                self.deliver(.failure(CameraError.captureTimeout))
                self.resume()
            }
        }
    }

    private func finishRequest(_ id: Int64) -> Bool {
        guard captures.removeValue(forKey: id) != nil else { return false }
        if let pending = pendingMeter {
            pendingMeter = nil
            setMeter(pending.0, ev: pending.1)
        }
        if whiteBalanceDirty {
            whiteBalanceDirty = false
            withDevice(applyWhiteBalance)
        }
        return true
    }

    func redevelop(_ data: Data, settings: RenderSettings) {
        developQueue.async {
            self.process(CapturedData(bytes: data, raw: true, metadata: [:]), render: settings)
        }
    }

    private func process(_ capture: CapturedData, render: RenderSettings) {
        do {
            let picture: CIImage
            if capture.raw {
                picture = try imaging.developed(capture.bytes, settings: render, seed: Float.random(in: 0...128))
            } else {
                guard let decoded = CIImage(data: capture.bytes, options: [.applyOrientationProperty: true]) else {
                    throw CameraError.decode
                }
                picture = imaging.render(imaging.crop(decoded, settings: render), look: render.look, tone: .displayReferred)
            }
            let encoded = try imaging.encode(picture, metadata: capture.metadata, settings: render)
            let saved = try CaptureVault.save(encoded, dng: capture.raw && render.keepRAW ? capture.bytes : nil,
                                              metadata: capture.metadata, settings: render)
            deliver(.success(saved))
            CaptureVault.export(saved) { [weak self] outcome in
                switch outcome {
                case .saved: break
                case .photoOnly: self?.report("成片已存到系统相册，DNG 可在拍摄记录中查看")
                case .localOnly: self?.report(CameraError.save.localizedDescription)
                }
            }
        } catch { deliver(.failure(error)) }
    }

    private func learnFinder(_ sample: (key: String, quantiles: [Float]), dng: Data, render: RenderSettings) {
        guard let developed = try? imaging.developedQuantiles(dng, settings: render) else { return }
        queue.async { self.calibration.learn(sample.key, preview: sample.quantiles, photo: developed) }
    }

    private func report(_ text: String) { DispatchQueue.main.async { [weak self] in self?.onStatus?(text) } }
    private func deliver(_ result: Result<SavedCapture, Error>) {
        DispatchQueue.main.async { [weak self] in self?.onResult?(result) }
    }

    private func withDevice(_ change: (AVCaptureDevice) -> Void) {
        guard let device = input?.device else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            change(device)
        } catch { report(error.localizedDescription) }
    }
}

struct CapturedData {
    let bytes: Data
    let raw: Bool
    let metadata: [String: Any]
}

private final class PhotoRequest: NSObject, AVCapturePhotoCaptureDelegate {
    private var result: Result<CapturedData, Error>?
    private let willCapture: () -> Void
    private let completion: (Result<CapturedData, Error>) -> Void

    init(willCapture: @escaping () -> Void, completion: @escaping (Result<CapturedData, Error>) -> Void) {
        self.willCapture = willCapture
        self.completion = completion
    }

    func photoOutput(_ output: AVCapturePhotoOutput, willCapturePhotoFor resolvedSettings: AVCaptureResolvedPhotoSettings) {
        willCapture()
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        if let error { result = .failure(error) }
        else if let data = photo.fileDataRepresentation() {
            result = .success(CapturedData(bytes: data, raw: photo.isRawPhoto, metadata: photo.metadata))
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor settings: AVCaptureResolvedPhotoSettings, error: Error?) {
        if let error { completion(.failure(error)) }
        else { completion(result ?? .failure(CameraError.decode)) }
    }
}
