import CoreMotion
import SwiftUI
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
    @Published var status = "正在连接相机"
    @Published var telemetry = "—"
    @Published var histogram: [Float] = []
    @Published var marker: CGPoint?
    @Published var photos: [SavedCapture] = []
    @Published var legacyPhotos: [LegacyPhoto] = []
    @Published var entries: [LUTEntry] = []
    @Published var selected = "original"
    @Published var roll = 0.0
    @Published var ready = false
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
        camera.update(settings)
        camera.onStatus = { [weak self] value in self?.status = value }
        camera.onStats = { [weak self] bins, line in
            self?.histogram = bins
            self?.telemetry = line
            self?.ready = true
        }
        camera.onResult = { [weak self] result in
            switch result {
            case .success: self?.refreshPhotos()
            case let .failure(error): self?.status = error.localizedDescription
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
        if motion.isAccelerometerAvailable {
            motion.accelerometerUpdateInterval = 1 / 12
            motion.startAccelerometerUpdates(to: .main) { [weak self] sample, _ in
                guard let acceleration = sample?.acceleration else { return }
                self?.roll = atan2(acceleration.x, -acceleration.y)
            }
        }
    }

    func stop() {
        cancelTimer()
        ready = false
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
        guard ready, !switching else { return }
        if countdown > 0 { cancelTimer(); return }
        guard timer > 0 else { camera.shoot(); return }
        countdown = timer
        countdownTask = Task {
            while countdown > 0 {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                countdown -= 1
            }
            guard ready, !switching else { return }
            camera.shoot()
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
        let defaults = UserDefaults.standard
        let legacyID = entries.first(where: { $0.id == id }).map(Self.legacyID) ?? id
        let old = defaults.data(forKey: "styleAdjustments.v1")
            .flatMap { try? JSONDecoder().decode([String: LegacyLook].self, from: $0) }?[legacyID]
        var migrated = LookSettings()
        migrated.strength = min(1, max(0, old?.strength ?? 1))
        migrated.grain = min(1, max(0, old?.grain ?? 0))
        migrated.bloom = min(1, max(0, old?.bloom ?? 0))
        migrated.halation = min(1, max(0, old?.halation ?? 0))
        let controls = defaults.data(forKey: "look.v2." + id)
            .flatMap { try? JSONDecoder().decode(LookSettings.self, from: $0) } ?? migrated
        settings.look = Look(name: name, cube: cube, settings: controls)
        defaults.set(id, forKey: "selectedStyleID")
    }

    func persistLook() {
        UserDefaults.standard.set(try? JSONEncoder().encode(settings.look.settings), forKey: "look.v2." + selected)
    }

    func refreshPhotos() {
        photos = CaptureVault.list()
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
    @State private var startingZoom: CGFloat?
    @State private var importingLUT = false
    @State private var importingRAW = false
    @State private var renaming: LUTEntry?
    @State private var name = ""
    @State private var developmentEV: Float = 0
    @State private var showRename = false
    private let accent = Color(red: 1, green: 0.74, blue: 0.44)

    enum Panel: String, Identifiable {
        case exposure, white, style, settings, album
        var id: String { rawValue }
        var title: String {
            switch self {
            case .exposure: return "曝光与对焦"
            case .white: return "白平衡"
            case .style: return "成像风格"
            case .settings: return "相机设置"
            case .album: return "拍摄记录"
            }
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let available = max(100, geometry.size.height - 195)
            let height = min(available, geometry.size.width / model.settings.shape.ratio)
            VStack(spacing: 0) {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("零锐化相机").font(.headline)
                        Text(model.status).font(.caption2.monospaced()).foregroundStyle(accent).lineLimit(2)
                    }
                    Spacer()
                    button("slider.horizontal.3", "设置") { sheet = .settings }
                }
                .padding(.horizontal, 18)
                .frame(height: 52)
                Spacer(minLength: 0)
                finder.frame(width: height * model.settings.shape.ratio, height: height)
                Spacer(minLength: 0)
                controls.padding(.horizontal, 16)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background(.black)
        .foregroundStyle(.white)
        .preferredColorScheme(.dark)
        .task { if phase == .active { model.start() } }
        .onChange(of: phase) { _, value in
            if value == .active { model.start() } else { model.stop() }
        }
        .sheet(item: $sheet) { item in panel(item) }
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
            Finder(surface: model.camera.preview, shutter: {
                if sheet == nil && phase == .active { model.shoot(timer: timer) }
            }, tap: model.focus, hold: { model.setMeter(.spot($0)) })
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
                    .padding(8)
                    .allowsHitTesting(false)
                }
            }
            .clipped()
            .border(.white.opacity(0.13), width: 1)
        }
    }

    private var controls: some View {
        VStack(spacing: 7) {
            HStack {
                Text(model.telemetry).font(.caption2.monospaced()).foregroundStyle(.secondary)
                Spacer()
                if case .spot = model.meter {
                    Button("取消点测光") { model.setMeter(.continuous) }
                        .font(.caption).foregroundStyle(accent)
                } else if model.meter == .locked {
                    Button("解除曝光锁") { model.setMeter(.continuous) }
                        .font(.caption).foregroundStyle(accent)
                }
                if model.settings.zoom != 1 && model.lens != .crop {
                    Text(String(format: "%.1f×", Double(model.settings.zoom))).font(.caption2.monospaced())
                }
            }
            HStack(spacing: 8) {
                ForEach(model.camera.lenses) { lens in
                    Button(lens.title) { model.selectLens(lens) }
                        .font(.system(.caption, design: .monospaced).weight(.medium))
                        .padding(.horizontal, 12).frame(minHeight: 34)
                        .background(model.lens == lens ? accent : Color.white.opacity(0.09), in: Capsule())
                        .foregroundStyle(model.lens == lens ? Color.black : .white)
                        .disabled(model.switching)
                }
            }
            HStack {
                button("photo.on.rectangle", "拍摄记录") { sheet = .album }
                button("plusminus", "曝光与对焦") { sheet = .exposure }
                Spacer(minLength: 6)
                Button { model.shoot(timer: timer) } label: {
                    ZStack {
                        Circle().strokeBorder(accent, lineWidth: 1.5).frame(width: 64, height: 64)
                        Circle().fill(.white).frame(width: 52, height: 52)
                    }
                }
                .accessibilityLabel("快门").disabled(!model.ready || model.switching)
                Spacer(minLength: 6)
                button("sun.max", "白平衡") { sheet = .white }
                button("circle.lefthalf.filled", "成像风格") { sheet = .style }
            }
            .frame(height: 75)
        }
        .padding(.bottom, 4)
    }

    private func button(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 19)).frame(width: 42, height: 44) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
    }

    private func panel(_ item: Panel) -> some View {
        NavigationStack {
            Form {
                switch item {
                case .exposure: exposurePanel
                case .white: whitePanel
                case .style: stylePanel
                case .settings: settingsPanel
                case .album: albumPanel
                }
            }
            .tint(accent)
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { sheet = nil }.foregroundStyle(accent) } }
        }
        .presentationDetents(item == .album || item == .style ? [.large] : [.medium, .large])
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
                ForEach(model.entries) { entry in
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
                Button("导入 .cube") { sheet = nil; importingLUT = true }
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
            Section("取景辅助") {
                Toggle("网格线", isOn: $grid)
                Toggle("水平仪", isOn: $level)
                Toggle("直方图", isOn: $model.settings.histogram)
                Toggle("过曝斑马纹", isOn: $model.settings.zebra)
            }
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

    private var albumPanel: some View {
        Group {
            Section("重新冲洗") {
                LabeledContent("冲洗曝光", value: String(format: "%+.1f EV", developmentEV))
                Slider(value: $developmentEV, in: -3...3, step: 0.1)
                Button("从文件打开 DNG") { sheet = nil; importingRAW = true }
            }
            if !model.legacyPhotos.isEmpty {
                Section("旧版本拍摄记录") {
                    ForEach(model.legacyPhotos) { photo in
                        NavigationLink {
                            LegacyPhotoView(photo: photo) { model.develop(photo, ev: developmentEV) }
                        } label: {
                            Text(photo.title.isEmpty ? "旧版照片" : photo.title)
                        }
                    }
                }
            }
            Section("本机拍摄") {
                if model.photos.isEmpty { Text("暂无照片").foregroundStyle(.secondary) }
                ForEach(model.photos) { capture in
                    NavigationLink {
                        ScrollView {
                            if let image = capture.thumbnail(maxSize: 1800) {
                                Image(uiImage: image).resizable().scaledToFit()
                            }
                            Text(capture.note).font(.caption).padding()
                            ShareLink(item: capture.image) { Label("分享照片", systemImage: "square.and.arrow.up") }
                            if let raw = capture.raw {
                                Button("以当前风格重新冲洗") {
                                    model.develop(raw, ev: developmentEV, crop: capture.framing.zoom, shape: capture.framing.shape)
                                }.padding()
                                ShareLink(item: raw) { Label("分享 DNG", systemImage: "square.and.arrow.up") }
                            }
                        }
                    } label: {
                        HStack {
                            if let image = capture.thumbnail(maxSize: 104) {
                                Image(uiImage: image).resizable().scaledToFill().frame(width: 52, height: 52).clipped()
                            }
                            Text(capture.note).font(.caption).lineLimit(3)
                        }
                    }
                }
            }
        }
    }
}
