import CoreMotion
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@main
struct ZeroSharpCameraApp: App {
    var body: some Scene {
        WindowGroup {
            if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                Color.black
            } else {
                CameraScreen()
            }
        }
    }
}

@MainActor
final class CameraModel: ObservableObject {
    let camera = CameraSession()
    let library = LUTLibrary()
    let filmPreviewRenderer = FilmPreviewRenderer()
    @Published var settings = RenderSettings() { didSet { camera.update(settings) } }
    @Published var lens = Lens.wide
    @Published var switching = false
    @Published var meter = MeterMode.continuous
    @Published var ev: Float = 0
    @Published var iso: Float = 100
    @Published var shutterIndex = 6.0
    @Published var manualFocus = false
    @Published var lensPosition: Float = 0.5
    @Published var kelvin: Float = 5200
    @Published var tint: Float = 0
    @Published var pro = false
    @Published var countdown = 0
    @Published var status = ""
    @Published var interruption: String?
    @Published var telemetry = "—"
    @Published var histogram: [Float] = []
    @Published var marker: CGPoint?
    @Published var photos: [SavedCapture] = []
    @Published var legacyPhotos: [LegacyPhoto] = []
    @Published var entries: [LUTEntry] = []
    @Published var selected = "original"
    @Published var roll = 0.0
    @Published var format = "连接相机"
    @Published var shutterPending = false
    @Published var flash = false
    @Published var thumbnail: UIImage?
    private var noticeTask: Task<Void, Never>?
    private var flashTask: Task<Void, Never>?
    private var countdownTask: Task<Void, Never>?
    private var selectionToken = UUID()
    private let motion = CMMotionManager()
    static let shutterSpeeds: [Double] = [1/8000, 1/4000, 1/2000, 1/1000, 1/500, 1/250, 1/125, 1/60, 1/30, 1/15, 1/8, 1/4, 1/2, 1]

    init() {
        let defaults = UserDefaults.standard
        settings.shape = FrameShape(rawValue: defaults.string(forKey: "frameAspect") ?? "") ?? .native
        settings.jpeg = defaults.string(forKey: "fileFormat") != "heic"
        settings.keepRAW = defaults.object(forKey: "saveDNG") as? Bool ?? true
        settings.quality = defaults.object(forKey: "jpegQuality") as? Double ?? 0.95
        settings.histogram = defaults.bool(forKey: "showHistogram")
        settings.zebra = defaults.bool(forKey: "zebra")
        settings.finderCalibration = defaults.object(forKey: "finderCalibration") as? Bool ?? true
        camera.update(settings)
        camera.onFormat = { [weak self] value in self?.format = value }
        camera.onInterruption = { [weak self] value in self?.interruption = value }
        camera.onStatus = { [weak self] value in self?.notice(value, seconds: 5) }
        camera.onShutter = { [weak self] in
            guard let self else { return }
            self.flashTask?.cancel()
            self.flash = true
            self.flashTask = Task {
                do { try await Task.sleep(for: .milliseconds(90)) } catch { return }
                self.flash = false
            }
            self.notice("正在冲洗…", seconds: 6)
        }
        camera.onStats = { [weak self] bins, line in
            guard let self else { return }
            if self.settings.histogram { self.histogram = bins }
            if self.telemetry != line { self.telemetry = line }
        }
        camera.onResult = { [weak self] result in
            guard let self else { return }
            self.shutterPending = false
            switch result {
            case .success:
                self.refreshPhotos()
                self.notice("已保存到拍摄记录")
            case let .failure(error):
                self.notice(error.localizedDescription, seconds: 5)
            }
        }
        reloadLUTs()
        refreshPhotos()
        legacyPhotos = LegacyPhoto.load()
        if let old = defaults.string(forKey: "selectedStyleID"),
           let entry = entries.first(where: { $0.id == old || Self.legacyID($0) == old }) {
            selectStyle(entry)
        }
    }

    func start() {
        camera.start()
        setLevelEnabled(UserDefaults.standard.bool(forKey: "showLevel"))
    }

    func setLevelEnabled(_ enabled: Bool) {
        if !enabled { motion.stopAccelerometerUpdates(); return }
        guard motion.isAccelerometerAvailable, !motion.isAccelerometerActive else { return }
        motion.accelerometerUpdateInterval = 1 / 12
        motion.startAccelerometerUpdates(to: .main) { [weak self] sample, _ in
            guard let acceleration = sample?.acceleration else { return }
            self?.roll = atan2(acceleration.x, -acceleration.y)
        }
    }

    func stop() {
        cancelTimer()
        format = "相机暂停"
        motion.stopAccelerometerUpdates()
        camera.stop()
    }

    func selectLens(_ target: Lens) {
        guard !switching, target != lens else { return }
        switching = true
        camera.select(target) { [weak self] success in
            guard let self else { return }
            self.switching = false
            if success {
                let sameSensor = self.lens.kind == target.kind && self.lens.position == target.position
                self.lens = target
                if !sameSensor {
                    if case .spot = self.meter { self.meter = .continuous }
                    if self.meter == .locked { self.meter = .continuous }
                    self.manualFocus = false
                    self.marker = nil
                }
                self.settings.zoom = target == .crop ? 2 : 1
            }
        }
    }

    func zoom(_ proposed: CGFloat) { settings.zoom = min(4, max(1, proposed)) }

    func setMeter(_ mode: MeterMode) {
        meter = mode
        if case let .spot(point) = mode { marker = point }
        else { marker = nil }
        camera.exposure(mode, ev: ev)
    }

    func bias(_ value: Float) {
        ev = value
        camera.exposure(meter, ev: value)
    }

    func setManualExposure() {
        let speed = Self.shutterSpeeds[Int(shutterIndex.rounded())]
        setMeter(.manual(iso: iso, seconds: speed))
    }

    func focus(_ point: CGPoint) {
        manualFocus = false
        camera.focus(at: point)
        if case .spot = meter { return }
        marker = point
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if marker == point, case .continuous = meter { marker = nil }
        }
    }

    func setPro(_ value: Bool) {
        camera.setProRAW(value) { [weak self] success in
            self?.pro = value && success
        }
    }

    func shoot(timer: Int) {
        if countdown > 0 { cancelTimer(); return }
        guard !switching, !shutterPending else {
            notice(switching ? "正在切换镜头…" : "正在拍摄或冲洗…")
            return
        }
        guard timer > 0 else { fire(); return }
        countdown = timer
        countdownTask = Task {
            while countdown > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                countdown -= 1
            }
            guard !switching else { notice("镜头仍在切换，请重新拍摄"); return }
            fire()
        }
    }

    private func fire() {
        shutterPending = true
        notice("正在拍摄…", seconds: 8)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        camera.shoot()
    }

    func notice(_ message: String, seconds: Int = 3) {
        noticeTask?.cancel()
        status = message
        noticeTask = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            if status == message { status = "" }
        }
    }

    func cancelTimer() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = 0
    }

    func reloadLUTs() {
        do { entries = library.bundled + (try library.imported()) }
        catch {
            entries = library.bundled
            status = error.localizedDescription
        }
    }

    func selectStyle(_ entry: LUTEntry?) {
        let token = UUID()
        selectionToken = token
        guard let entry, let url = library.url(entry) else {
            apply(id: "original", name: "原片", cube: nil)
            return
        }
        Task {
            do {
                let cube = try await Task.detached(priority: .userInitiated) { try Cube.read(url) }.value
                if selectionToken == token { apply(id: entry.id, name: entry.name, cube: cube) }
            } catch { if selectionToken == token { status = error.localizedDescription } }
        }
    }

    func importLUT(_ url: URL) {
        let store = library
        Task {
            do {
                let (entry, cube) = try await Task.detached(priority: .userInitiated) { try store.add(url) }.value
                reloadLUTs()
                selectionToken = UUID()
                apply(id: entry.id, name: entry.name, cube: cube)
            } catch { status = error.localizedDescription }
        }
    }

    func rename(_ entry: LUTEntry, to name: String) {
        do {
            let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { return }
            var records = try library.imported()
            guard let index = records.firstIndex(where: { $0.id == entry.id }) else { return }
            records[index].name = name
            try library.save(records)
            if selected == entry.id { settings.look.name = name }
            reloadLUTs()
        } catch { status = error.localizedDescription }
    }

    func remove(_ entry: LUTEntry) {
        do {
            let records = try library.imported()
            guard records.contains(where: { $0.id == entry.id }) else { return }
            try library.save(records.filter { $0.id != entry.id })
            if let url = library.url(entry) { try FileManager.default.removeItem(at: url) }
            if selected == entry.id { selectStyle(nil) }
            reloadLUTs()
        } catch { status = error.localizedDescription }
    }

    private static func legacyID(_ entry: LUTEntry) -> String {
        entry.id.hasPrefix("bundle:") ? "bundle:/" + entry.fileName : "import:" + entry.id
    }

    private struct LegacyLook: Decodable {
        var strength: Double?
        var grain: Double?
        var bloom: Double?
        var halation: Double?
    }

    private func apply(id: String, name: String, cube: Cube?) {
        selected = id
        settings.look = Look(name: name, cube: cube, settings: lookSettings(id))
        UserDefaults.standard.set(id, forKey: "selectedStyleID")
    }

    func lookSettings(_ id: String) -> LookSettings {
        let defaults = UserDefaults.standard
        let legacyID = entries.first(where: { $0.id == id }).map(Self.legacyID) ?? id
        let old = defaults.data(forKey: "styleAdjustments.v1")
            .flatMap { try? JSONDecoder().decode([String: LegacyLook].self, from: $0) }?[legacyID]
        let entry = entries.first { $0.id == id }
        let defaultGrain = entry.map { $0.group.grain($0.name) } ?? 0
        var migrated = LookSettings()
        migrated.strength = min(1, max(0, old?.strength ?? 1))
        migrated.grain = min(1, max(0, old?.grain ?? defaultGrain))
        migrated.bloom = min(1, max(0, old?.bloom ?? 0))
        migrated.halation = min(1, max(0, old?.halation ?? 0))
        return defaults.data(forKey: "look.v2." + id)
            .flatMap { try? JSONDecoder().decode(LookSettings.self, from: $0) } ?? migrated
    }

    func persistLook() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings.look.settings), forKey: "look.v2." + selected)
    }

    func refreshPhotos() {
        photos = CaptureVault.list()
        thumbnail = photos.first?.thumbnail(maxSize: 130)
    }

    func develop(_ photo: LegacyPhoto, ev: Float) {
        var recipe = settings
        recipe.zoom = CGFloat(max(1, photo.record?.crop ?? (photo.record?.lens == "wide2x" ? 2 : 1)))
        recipe.shape = FrameShape(rawValue: photo.record?.aspect ?? "") ?? .native
        recipe.developmentEV = ev
        Task {
            do { camera.redevelop(try await photo.dng(), settings: recipe) }
            catch { status = error.localizedDescription }
        }
    }

    func develop(_ url: URL, ev: Float, crop: CGFloat = 1, shape: FrameShape? = nil) {
        var recipe = settings
        recipe.zoom = crop
        if let shape { recipe.shape = shape }
        recipe.developmentEV = ev
        let camera = camera
        Task {
            do {
                let data = try await Task.detached { () throws -> Data in
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    return try Data(contentsOf: url, options: .mappedIfSafe)
                }.value
                camera.redevelop(data, settings: recipe)
            } catch { status = error.localizedDescription }
        }
    }
}

struct CameraScreen: View {
    @StateObject private var model = CameraModel()
    @Environment(\.scenePhase) private var phase
    @AppStorage("showGrid") private var grid = false
    @AppStorage("showLevel") private var level = false
    @AppStorage("selfTimer") private var timer = 0
    @State private var sheet: Panel?
    @State private var recentCapture: SavedCapture?
    @State private var quick: Quick?
    @State private var lastRear = Lens.wide

    private enum Quick { case exposure, looks }
    @State private var startingZoom: CGFloat?
    @State private var importingLUT = false
    @State private var importingRAW = false
    @State private var importDNGOnDismiss = false
    @State private var renaming: LUTEntry?
    @State private var name = ""
    @State private var developmentEV: Float = 0
    @State private var showRename = false
    private let accent = Color(red: 1, green: 0.74, blue: 0.44)

    enum Panel: String, Identifiable {
        case exposure, white, style, settings, album, recent
        var id: String { rawValue }
        var title: String {
            switch self {
            case .exposure: return "曝光与对焦"
            case .white: return "白平衡"
            case .style: return "成像风格"
            case .settings: return "相机设置"
            case .album: return "拍摄记录"
            case .recent: return "最新照片"
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let available = max(120, geometry.size.height - (quick == .looks ? 293 : 198))
            let height = min(available, geometry.size.width / model.settings.shape.ratio)
            VStack(spacing: 0) {
                header
                Spacer(minLength: 0)
                finder
                    .frame(width: height * model.settings.shape.ratio, height: height)
                    .overlay(alignment: .bottom) { lensStrip.padding(.bottom, 10) }
                    .overlay(alignment: .top) {
                        if let message = model.interruption ?? (model.status.isEmpty ? nil : model.status) {
                            Text(message)
                                .font(.caption.weight(.medium))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 12).padding(.vertical, 7)
                                .background(.black.opacity(0.8), in: Capsule())
                                .padding(8)
                                .allowsHitTesting(false)
                        }
                    }
                Spacer(minLength: 0)
                controls
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.black)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .task { if phase == .active { model.start() } }
        .onChange(of: phase) { _, value in
            if value == .active { model.start() }
            if value == .background { model.stop() }
        }
        .onChange(of: level) { _, enabled in model.setLevelEnabled(enabled && phase == .active) }
        .sheet(item: $sheet, onDismiss: {
            guard importDNGOnDismiss else { return }
            importDNGOnDismiss = false
            importingRAW = true
        }) { item in panel(item) }
        .fileImporter(isPresented: $importingLUT, allowedContentTypes: [.item]) { result in
            switch result {
            case let .success(url): model.importLUT(url)
            case let .failure(error): model.status = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $importingRAW, allowedContentTypes: [UTType(filenameExtension: "dng") ?? .rawImage]) { result in
            switch result {
            case let .success(url): model.develop(url, ev: developmentEV)
            case let .failure(error): model.status = error.localizedDescription
            }
        }
    }

    private var finder: some View {
        GeometryReader { geo in
            Finder(surface: model.camera.preview,
                   hardwareShutterEnabled: sheet == nil && phase == .active && !importingLUT && !importingRAW,
                   shutter: { model.shoot(timer: timer) },
                   tap: model.focus, hold: { model.setMeter(.spot($0)) })
            .gesture(MagnifyGesture().onChanged { value in
                if startingZoom == nil { startingZoom = model.settings.zoom }
                model.zoom((startingZoom ?? 1) * value.magnification)
            }.onEnded { _ in startingZoom = nil })
            .overlay {
                ZStack {
                    if grid {
                        Path { p in
                            for fraction in [1.0 / 3, 2.0 / 3] {
                                let x = geo.size.width * fraction
                                let y = geo.size.height * fraction
                                p.move(to: CGPoint(x: x, y: 0)); p.addLine(to: CGPoint(x: x, y: geo.size.height))
                                p.move(to: CGPoint(x: 0, y: y)); p.addLine(to: CGPoint(x: geo.size.width, y: y))
                            }
                        }.stroke(.white.opacity(0.4), lineWidth: 0.6)
                    }
                    if level {
                        Capsule().fill(abs(model.roll) < 0.035 ? Color.green : Color.white.opacity(0.65))
                            .frame(width: 56, height: 1).rotationEffect(.radians(-model.roll))
                    }
                    if let p = model.marker {
                        RoundedRectangle(cornerRadius: 5).stroke(accent, lineWidth: 1)
                            .frame(width: 42, height: 42)
                            .position(x: p.x * geo.size.width, y: p.y * geo.size.height)
                    }
                    if model.countdown > 0 {
                        Text("\(model.countdown)").font(.system(size: 62, weight: .light, design: .monospaced))
                    }
                }
                .allowsHitTesting(false)
            }
            .overlay(alignment: .bottomLeading) {
                if model.settings.histogram {
                    HStack(alignment: .bottom, spacing: 1) {
                        ForEach(Array(model.histogram.enumerated()), id: \.offset) { _, value in
                            Rectangle().fill(.white.opacity(0.75)).frame(width: 2, height: CGFloat(value) * 28 + 1)
                        }
                    }
                    .padding(5)
                    .background(.black.opacity(0.5))
                    .padding(.leading, 8)
                    .padding(.bottom, 64)
                    .allowsHitTesting(false)
                }
            }
            .overlay { Color.black.opacity(model.flash ? 0.68 : 0).allowsHitTesting(false) }
            .clipped()
            .border(.white.opacity(0.13), width: 1)
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(model.format == "Bayer RAW · 单帧" ? "RAW" : model.format)
                .font(.system(.caption2, design: .monospaced).weight(.semibold))
                .lineLimit(1)
                .padding(.horizontal, 9).padding(.vertical, 6)
                .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 5))
            Spacer()
            Menu {
                Picker("画幅", selection: $model.settings.shape) {
                    ForEach(FrameShape.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("自拍计时", selection: $timer) {
                    Text("关闭计时").tag(0)
                    Text("3 秒").tag(3)
                    Text("10 秒").tag(10)
                }
                Toggle("网格", isOn: $grid)
                Toggle("水平仪", isOn: $level)
            } label: {
                Text(timer == 0 ? model.settings.shape.rawValue : "\(model.settings.shape.rawValue)  ·  \(timer)s")
                    .font(.system(.caption, design: .monospaced))
                    .frame(minWidth: 48, minHeight: 44)
            }
            .accessibilityLabel("画幅与计时")
            button("slider.horizontal.3", "设置") { sheet = .settings }
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .onChange(of: model.settings.shape) { _, value in
            UserDefaults.standard.set(value.rawValue, forKey: "frameAspect")
        }
    }

    private var lensStrip: some View {
        HStack(spacing: 2) {
            let lenses = model.camera.lenses.filter { $0 != .front }
            ForEach(lenses) { lens in
                let selected = model.lens == lens
                Button {
                    lastRear = lens
                    model.selectLens(lens)
                } label: {
                    Text(lens.title)
                        .font(.system(.caption, design: .monospaced).weight(selected ? .bold : .medium))
                        .frame(width: 44, height: 44)
                        .background {
                            if selected { Circle().fill(accent).frame(width: 36, height: 36) }
                        }
                        .foregroundStyle(selected ? .black : .white)
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(.horizontal, 3)
        .background(.black.opacity(0.74), in: Capsule())
        .opacity(model.lens == .front ? 0 : 1)
        .allowsHitTesting(model.lens != .front && !model.switching)
        .accessibilityHidden(model.lens == .front)
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button { sheet = .exposure } label: {
                    Text(model.telemetry).font(.caption2.monospaced()).lineLimit(1)
                        .minimumScaleFactor(0.75)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                Button {
                    if model.meter == .locked { model.setMeter(.continuous) }
                    else if case .spot = model.meter { model.setMeter(.continuous) }
                    else { quick = quick == .exposure ? nil : .exposure }
                } label: {
                    Text(exposureLabel)
                        .font(.caption2.monospaced())
                        .foregroundStyle(quick == .exposure ? accent : .white)
                        .padding(.horizontal, 6).frame(minWidth: 48, minHeight: 44)
                }
                whiteBalanceMenu
                Button { quick = quick == .looks ? nil : .looks } label: {
                    Image(systemName: "camera.filters").font(.system(size: 15))
                        .foregroundStyle(quick == .looks || model.selected != "original" ? accent : .white)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("滤镜")
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 18)
            quickBar
            HStack(spacing: 0) {
                albumButton.frame(maxWidth: .infinity, alignment: .center)
                shutterButton
                button("camera.rotate", "切换前后摄像头") {
                    if model.lens != .front { lastRear = model.lens }
                    model.selectLens(model.lens == .front ? lastRear : .front)
                }
                .frame(maxWidth: .infinity)
                .opacity(model.camera.lenses.contains(.front) ? 1 : 0)
                .disabled(!model.camera.lenses.contains(.front))
            }
            .frame(height: 79)
        }
        .padding(.bottom, 2)
        .background(Color(white: 0.065))
    }

    private var exposureLabel: String {
        if model.meter == .locked { return "AE-L" }
        if case .spot = model.meter { return "点测光" }
        if case .manual = model.meter { return "M" }
        return String(format: "%+.1f EV", model.ev)
    }

    private var whiteBalanceMenu: some View {
        Menu {
            Button("自动") { model.settings.whiteBalance = .automatic }
            Button("锁定") { model.settings.whiteBalance = .locked }
            Button("日光 · 5500 K") { model.settings.whiteBalance = .manual(5500, 0) }
            Button("暖光 · 3000 K") { model.settings.whiteBalance = .manual(3000, 0) }
            Button("色温及色调…") { sheet = .white }
        } label: {
            Text("WB").font(.caption2.monospaced()).frame(width: 44, height: 44)
        }
        .accessibilityLabel("白平衡")
    }

    private var quickBar: some View {
        Group {
            switch quick {
            case .exposure:
                HStack(spacing: 10) {
                    Button("AE-L") { model.setMeter(.locked); quick = nil }
                    Slider(value: Binding(get: { model.ev }, set: model.bias), in: -3...3, step: 0.1)
                        .accessibilityLabel("曝光补偿")
                        .disabled(isManual)
                    Button("0") { model.bias(0) }
                }
                .font(.caption.monospaced())
                .padding(.horizontal, 18)
                .tint(accent)
            case .looks:
                FilmPreviewStrip(surface: model.camera.preview, renderer: model.filmPreviewRenderer,
                                 entries: model.entries, selected: model.selected, accent: accent,
                                 url: model.library.url, adjustments: model.lookSettings,
                                 select: model.selectStyle, manage: { sheet = .style })
            case nil:
                if model.selected != "original" {
                    Button { quick = .looks } label: {
                        Label(model.settings.look.name, systemImage: "camera.filters")
                            .font(.caption2).foregroundStyle(accent)
                    }
                    .padding(.top, 3)
                }
            }
        }
        .frame(height: quick == .looks ? 123 : 28)
    }

    private var albumButton: some View {
        Button {
            recentCapture = model.photos.first
            sheet = recentCapture == nil ? .album : .recent
        } label: {
            Group {
                if let thumbnail = model.thumbnail {
                    Image(uiImage: thumbnail).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo.on.rectangle")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: 44, height: 44)
            .background(.white.opacity(0.08))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.photos.isEmpty ? "拍摄记录" : "查看最新照片")
        .contextMenu {
            Button("全部照片", systemImage: "square.grid.3x3") { sheet = .album }
        }
    }

    private var shutterButton: some View {
        Button { model.shoot(timer: timer) } label: {
            ZStack {
                Circle().strokeBorder(.white.opacity(0.68), lineWidth: 2).frame(width: 68, height: 68)
                if model.shutterPending {
                    ProgressView().tint(.white)
                } else if model.countdown > 0 {
                    Image(systemName: "stop.fill").font(.system(size: 27))
                } else {
                    Circle().fill(.white).frame(width: 55, height: 55)
                }
            }
            .frame(width: 76, height: 76)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(model.countdown > 0 ? "取消自拍" : "快门")
        .accessibilityValue(model.shutterPending ? "正在拍摄" : "")
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 19)).frame(width: 42, height: 44) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func panel(_ item: Panel) -> some View {
        NavigationStack {
            Group {
                if item == .album {
                    albumPanel
                } else if item == .recent, let capture = recentCapture {
                    CaptureDetail(capture: capture, developmentEV: $developmentEV) { developCapture(capture) }
                        .toolbar {
                            ToolbarItem(placement: .topBarLeading) {
                                NavigationLink { albumPanel.navigationTitle("拍摄记录") } label: {
                                    Image(systemName: "square.grid.3x3")
                                }
                                .accessibilityLabel("全部照片")
                            }
                        }
                } else {
                    Form {
                        switch item {
                        case .exposure: exposurePanel
                        case .white: whitePanel
                        case .style: stylePanel
                        case .settings: settingsPanel
                        case .album, .recent: EmptyView()
                        }
                    }
                }
            }
            .tint(accent)
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { sheet = nil }.foregroundStyle(accent) } }
        }
        .presentationDetents(item == .album || item == .recent || item == .style ? [.large] : [.medium, .large])
    }

    private var exposurePanel: some View {
        Group {
            Section("测光") {
                HStack {
                    Button("自动") { model.setMeter(.continuous) }
                    Spacer()
                    Button("锁定") { model.setMeter(.locked) }
                    Spacer()
                    Button("手动") { model.setManualExposure() }
                }.buttonStyle(.borderless)
                LabeledContent("曝光补偿", value: String(format: "%+.1f EV", model.ev))
                Slider(value: Binding(get: { model.ev }, set: model.bias), in: -3...3, step: 0.1)
                    .disabled(model.meter == .locked || isManual)
                LabeledContent("ISO", value: String(format: "%.0f", model.iso))
                Slider(value: $model.iso, in: 25...3200, step: 5).onChange(of: model.iso) { _, _ in model.setManualExposure() }
                let speed = CameraModel.shutterSpeeds[Int(model.shutterIndex)]
                LabeledContent("快门", value: speed >= 0.5 ? String(format: "%.2f s", speed) : "1/\(Int(1 / speed)) s")
                Slider(value: $model.shutterIndex, in: 0...Double(CameraModel.shutterSpeeds.count - 1), step: 1)
                    .onChange(of: model.shutterIndex) { _, _ in model.setManualExposure() }
            }
            Section("对焦") {
                Toggle("手动对焦", isOn: $model.manualFocus).onChange(of: model.manualFocus) { _, active in
                    model.camera.focus(position: active ? model.lensPosition : nil)
                }
                Slider(value: $model.lensPosition, in: 0...1).disabled(!model.manualFocus)
                    .onChange(of: model.lensPosition) { _, value in model.camera.focus(position: value) }
                Toggle("峰值对焦", isOn: $model.settings.peaking)
            }
        }
    }

    private var isManual: Bool {
        if case .manual = model.meter { return true }
        return false
    }

    private var whitePanel: some View {
        Group {
            HStack {
                Button("自动") { model.settings.whiteBalance = .automatic }
                Spacer()
                Button("锁定") { model.settings.whiteBalance = .locked }
            }.buttonStyle(.borderless)
            Section("预设") {
                ForEach([3000, 5500, 6500, 7500], id: \.self) { temperature in
                    let preset = ([3000: "白炽灯", 5500: "日光", 6500: "阴天", 7500: "阴影"][temperature] ?? "", Float(temperature))
                    Button(preset.0) {
                        model.kelvin = preset.1
                        model.tint = 0
                        model.settings.whiteBalance = .manual(preset.1, 0)
                    }
                }
            }
            Section("手动") {
                LabeledContent("色温", value: String(format: "%.0f K", model.kelvin))
                Slider(value: $model.kelvin, in: 2500...9000, step: 50)
                LabeledContent("色调", value: String(format: "%+.0f", model.tint))
                Slider(value: $model.tint, in: -60...60, step: 1)
            }
            .onChange(of: model.kelvin) { _, _ in model.settings.whiteBalance = .manual(model.kelvin, model.tint) }
            .onChange(of: model.tint) { _, _ in model.settings.whiteBalance = .manual(model.kelvin, model.tint) }
        }
    }

    private var stylePanel: some View {
        Group {
            Section(model.settings.look.name) {
                adjustment("风格强度", $model.settings.look.settings.strength)
                adjustment("颗粒", $model.settings.look.settings.grain)
                adjustment("高光柔光", $model.settings.look.settings.bloom)
                adjustment("红色光晕", $model.settings.look.settings.halation)
                adjustment("扩散", $model.settings.look.settings.diffusion)
            }
            Section("风格") {
                Button("原片") { model.selectStyle(nil) }
                Button("导入 .cube") { sheet = nil; importingLUT = true }
            }
            ForEach(FilmGroup.allCases, id: \.self) { group in
                let members = model.entries.filter { $0.group == group }
                if !members.isEmpty {
                    Section(group.rawValue) {
                        ForEach(members) { entry in
                            Button {
                                model.selectStyle(entry)
                            } label: {
                                HStack {
                                    Text(entry.name)
                                    Spacer()
                                    if model.selected == entry.id { Image(systemName: "checkmark") }
                                }
                            }
                            .contextMenu {
                                if !entry.id.hasPrefix("bundle:") {
                                    Button("重命名") {
                                        renaming = entry
                                        name = entry.name
                                        showRename = true
                                    }
                                    Button("移除", role: .destructive) { model.remove(entry) }
                                }
                            }
                        }
                    }
                }
            }
        }
        .alert("重命名风格", isPresented: $showRename) {
            TextField("名称", text: $name)
            Button("保存") { if let renaming { model.rename(renaming, to: name) } }
            Button("取消", role: .cancel) {}
        }
    }

    private func adjustment(_ title: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading) {
            LabeledContent(title, value: value.wrappedValue.formatted(.percent.precision(.fractionLength(0))))
            Slider(value: value, in: 0...1).onChange(of: value.wrappedValue) { _, _ in model.persistLook() }
        }
    }

    private var settingsPanel: some View {
        Group {
            Section("拍摄") {
                Toggle("Apple ProRAW 48MP", isOn: Binding(get: { model.pro }, set: model.setPro))
                    .disabled(model.lens != .wide)
                Text("主摄可用时请求 48MP ProRAW。Bayer RAW 使用单帧，ProRAW 可包含 Apple 计算摄影处理。")
                    .font(.footnote).foregroundStyle(.secondary)
                Picker("画幅", selection: $model.settings.shape) {
                    ForEach(FrameShape.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("自拍计时", selection: $timer) {
                    Text("关闭").tag(0)
                    Text("3 秒").tag(3)
                    Text("10 秒").tag(10)
                }
            }
            finderSection
            Section("保存") {
                Picker("照片编码", selection: $model.settings.jpeg) {
                    Text("JPEG").tag(true)
                    Text("HEIF").tag(false)
                }
                Toggle("保留 DNG 原片", isOn: $model.settings.keepRAW)
            }
        }
        .onChange(of: model.settings.shape) { _, value in UserDefaults.standard.set(value.rawValue, forKey: "frameAspect") }
        .onChange(of: model.settings.jpeg) { _, value in UserDefaults.standard.set(value ? "jpeg" : "heic", forKey: "fileFormat") }
        .onChange(of: model.settings.keepRAW) { _, value in UserDefaults.standard.set(value, forKey: "saveDNG") }
        .onChange(of: model.settings.histogram) { _, value in UserDefaults.standard.set(value, forKey: "showHistogram") }
        .onChange(of: model.settings.zebra) { _, value in UserDefaults.standard.set(value, forKey: "zebra") }
    }

    private var finderSection: some View {
        Section("取景辅助") {
            Toggle("网格线", isOn: $grid)
            Toggle("水平仪", isOn: $level)
            Toggle("直方图", isOn: $model.settings.histogram)
            Toggle("过曝斑马纹", isOn: $model.settings.zebra)
            Toggle("取景亮度对齐成片", isOn: $model.settings.finderCalibration)
                .onChange(of: model.settings.finderCalibration) { _, value in
                    UserDefaults.standard.set(value, forKey: "finderCalibration")
                }
            Button("重新学习取景亮度", role: .destructive) { model.camera.resetFinderCalibration() }
                .disabled(!model.settings.finderCalibration)
            Text("每拍一张 RAW，对比按快门时的取景和成片亮度，逐渐让取景接近成片。每颗镜头分开学习，前几张后才明显。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func developCapture(_ capture: SavedCapture) {
        guard let raw = capture.raw else { return }
        let framing = capture.framing
        model.develop(raw, ev: developmentEV, crop: framing.zoom, shape: framing.shape)
    }

    private var albumPanel: some View {
        CaptureGallery(captures: model.photos, legacyPhotos: model.legacyPhotos,
                       developmentEV: $developmentEV,
                       importDNG: { importDNGOnDismiss = true; sheet = nil },
                       develop: developCapture,
                       developLegacy: { model.develop($0, ev: developmentEV) })
    }
}
