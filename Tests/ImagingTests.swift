import XCTest
import CoreImage
import simd
import ImageIO
import UniformTypeIdentifiers
@testable import ZeroSharpCamera

/// 成像测试：用 App 的真实代码（RAWDeveloper → ImagePipeline → 全部 Metal 内核和 LUT）冲洗
/// Tools/imaging-tests/make_dngs.py 生成的“已知正确答案”的 DNG，把成片写成 PNG，
/// 再由 Tools/imaging-tests/analyze.py 逐块对答案、出报告。
///
/// 环境变量（xcodebuild 用 TEST_RUNNER_ 前缀传进来）：
///   ZS_TEST_DNG_DIR  测试 DNG 和 truth.json 所在文件夹
///   ZS_TEST_OUT_DIR  输出文件夹
final class ImagingTests: XCTestCase {

    private func dirs() throws -> (URL, URL) {
        let env = ProcessInfo.processInfo.environment
        guard let i = env["ZS_TEST_DNG_DIR"], let o = env["ZS_TEST_OUT_DIR"] else {
            throw XCTSkip("没有设置 ZS_TEST_DNG_DIR / ZS_TEST_OUT_DIR")
        }
        let out = URL(fileURLWithPath: o, isDirectory: true)
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        return (URL(fileURLWithPath: i, isDirectory: true), out)
    }

    private func writePNG(_ image: CGImage, to url: URL) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "png", code: 1)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw NSError(domain: "png", code: 2) }
    }

    /// 和 CameraViewModel.look(for:adjustments:) 相同；颗粒默认关掉（测量颜色和噪点时颗粒会干扰），另有一组带颗粒的。
    /// optics: nil = 风格默认的柔光/光晕；0 = 关掉；其他值 = 柔光和光晕都设成这个值（演示用）
    @MainActor
    private func look(_ style: FilmStyle, store: LUTStore, grain: Bool, optics: Float? = nil) -> LookParameters {
        let a = style.defaults
        return LookParameters(lut: store.baked(for: style, adjustments: a, useNative: true),
                              filmProfile: LookParameters.profile(style, a, native: true),
                              grain: grain ? a.grain : 0,
                              grainSize: a.grainSize,
                              halation: optics ?? a.halation,
                              bloom: optics ?? a.bloom,
                              vignette: a.vignette,
                              exposureEV: a.exposure,
                              contrast: a.contrast,
                              saturation: a.saturation,
                              temperature: a.temperature,
                              skinDeYellow: AppSettings().skinDeYellow ? 1 : 0)
    }

    @MainActor
    func testMeteringCropExcludesBrightBorders() throws {
        let full = CGRect(x: 0, y: 0, width: 400, height: 300)
        let center = CGRect(x: 50, y: 0, width: 300, height: 300)
        let border = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(to: full)
        let gray = CIImage(color: CIColor(red: 0.3, green: 0.3, blue: 0.3)).cropped(to: center)
        let image = gray.composited(over: border)
        let square = FrameAspect.r1x1.crop(image)
        XCTAssertEqual(square.extent, CGRect(x: 0, y: 0, width: 300, height: 300))
        let sample = try XCTUnwrap(Readback.rgbaFloat(square, maxSide: 300, context: CIContext()))
        for i in stride(from: 0, to: sample.values.count, by: 4) {
            if abs(sample.values[i] - sample.values[i + 1]) > 0.002 {
                XCTFail("画框外的红色进入白平衡样本")
                break
            }
        }
        XCTAssertEqual(FrameAspect.r4x3.crop(image).extent, full)
        XCTAssertEqual(FrameAspect.r16x9.crop(image).extent.height, 225)
        XCTAssertEqual(FrameAspect.r3x2.crop(image.oriented(.right)).extent.width, 267)
    }

    @MainActor
    func testEarlyPhoneToneRange() throws {
        let store = LUTStore()
        let styles = StyleLibrary.loadAll(store: store).styles
        let phone = try XCTUnwrap(styles.first { $0.category == .digital && $0.name == "Early iPhone" })
        let lut = try XCTUnwrap(store.lut(for: phone.id))
        func grey(_ style: FilmStyle, strength: Float) throws -> [Float] {
            var a = phone.defaults
            a.strength = strength
            let b = try XCTUnwrap(store.baked(for: style, adjustments: a, useNative: true))
            XCTAssertNil(b.logDomain)
            return b.data.withUnsafeBytes { bytes in
                let data = bytes.bindMemory(to: Float.self)
                let stride = 4 * (1 + lut.size + lut.size * lut.size)
                return (0..<lut.size).map { data[$0 * stride + 1] }
            }
        }
        let phoneGrey = try grey(phone, strength: 1)
        let off = try grey(phone, strength: 0)
        let url = URL(fileURLWithPath: "/Early iPhone.cube")
        let imported = FilmStyle(id: "import:test", name: phone.name, category: .imported,
                                 source: .imported(url), defaults: phone.defaults)
        store.set(lut, for: imported.id)
        let source = try grey(imported, strength: 1)
        for i in 0..<lut.size {
            XCTAssertEqual(off[i], Float(i) / Float(lut.size - 1), accuracy: 0.00001)
            if i > 0 { XCTAssertGreaterThan(phoneGrey[i], phoneGrey[i - 1]) }
        }
        XCTAssertGreaterThan(phoneGrey[2], source[2])
        XCTAssertLessThan(phoneGrey[lut.size / 4], source[lut.size / 4])
        XCTAssertGreaterThan(phoneGrey[3 * lut.size / 4], source[3 * lut.size / 4])
        XCTAssertEqual(phoneGrey[lut.size / 2], source[lut.size / 2], accuracy: 0.00001)
        XCTAssertLessThan(phoneGrey[lut.size - 2], source[lut.size - 2])
        XCTAssertEqual(phoneGrey.last, 1)
    }

    func testHardwareExposureRetainsRawBaseline() throws {
        let (input, output) = try dirs()
        let dng = try Data(contentsOf: input.appendingPathComponent("room_lit.dng"))
        let raw = try XCTUnwrap(CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image"))
        var settings = ProcessingSettings()
        settings.hardwareExposure = true
        settings.captureOffset = -0.5
        settings.cameraMetered = true
        let developer = RAWDeveloper()
        for (name, bias) in [("minus", Float(-1)), ("plus", Float(1))] {
            var frame: FrameParameters?
            let result = try developer.develop(dng: dng, look: LookParameters(), biasEV: bias,
                crop: 1, settings: settings, scale: 0.3, encode: false,
                prepared: { _, parameters in frame = parameters })
            let resolved = try XCTUnwrap(frame)
            XCTAssertTrue(resolved.liftMidtones)
            XCTAssertEqual(resolved.biasEV, 0)
            XCTAssertEqual(resolved.autoEV, raw.baselineExposure, accuracy: 0.0001)
            try writePNG(result.image, to: output.appendingPathComponent("room_lit__hardware_ev_\(name).png"))
        }
    }

    @MainActor
    func testDevelopReferenceScenes() throws {
        let (inDir, outDir) = try dirs()
        let truthData = try Data(contentsOf: inDir.appendingPathComponent("truth.json"))
        guard let truth = try JSONSerialization.jsonObject(with: truthData) as? [[String: Any]] else {
            XCTFail("truth.json 格式不对"); return
        }
        XCTAssertNotNil(KernelLibrary.kernels, KernelLibrary.errorMessage ?? "Metal 内核没加载")

        let store = LUTStore.shared
        let loaded = StyleLibrary.loadAll(store: store)
        let styles = loaded.styles
        let settings = AppSettings().processing
        var liveSettings = settings
        liveSettings.hardwareExposure = true
        let developer = RAWDeveloper()
        var log: [[String: Any]] = []
        let styleScenes: Set<String> = ["chart_D65", "ramp", "room_lit", "chart_D65_iso6400", "glow_night", "glow_window",
                                        "hue_ramps", "sky_gradient"]
        let glowScenes: Set<String> = ["glow_night", "glow_window"]

        for scene in truth {
            guard let file = scene["file"] as? String else { continue }
            let name = (file as NSString).deletingPathExtension
            let dng = try Data(contentsOf: inDir.appendingPathComponent(file))
            let list: [FilmStyle] = styleScenes.contains(name) ? styles : styles.filter { $0.id == FilmStyle.original.id }
            for style in list {
                let started = Date()
                let res = try developer.develop(dng: dng, look: look(style, store: store, grain: false), biasEV: 0, crop: 1,
                                                settings: settings, encode: false)
                let ms = Date().timeIntervalSince(started) * 1000
                if style.id == FilmStyle.original.id && name == "room_lit" {
                    // 重新冲洗使用拍摄记录里的增益和色温，测光与高光路径应与首次冲洗一致。
                    var saved = settings
                    saved.wbNeutral = res.wbNeutral
                    saved.wbFixed = res.wbGains
                    let again = try developer.develop(dng: dng, look: look(style, store: store, grain: false),
                                                       biasEV: 0, crop: 1, settings: saved, encode: false)
                    XCTAssertEqual(again.report.autoEV, res.report.autoEV, accuracy: 0.02)
                    XCTAssertEqual(again.report.headroom, res.report.headroom)
                    XCTAssertEqual(again.wbNeutral, res.wbNeutral)
                }
                let safe = style.id == FilmStyle.original.id ? "original"
                    : style.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
                let outName = "\(name)__\(safe).png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": style.name, "styleID": style.id, "file": outName,
                            "ms": ms, "monochrome": style.isMonochrome,
                            "statsMS": res.report.statsMS, "decodeMS": res.report.decodeMS,
                            "renderMS": res.report.renderMS, "headroom": res.report.headroom,
                            "wbGains": [res.wbGains.x, res.wbGains.y, res.wbGains.z],
                            "wbNeutral": res.wbNeutral.map { [$0.x, $0.y] } ?? []])
            }
            let originalLook = look(FilmStyle.original, store: store, grain: false)
            let live = try developer.develop(dng: dng, look: originalLook,
                biasEV: 0, crop: 1, settings: liveSettings, scale: 0.25, encode: false)
            try writePNG(live.image, to: outDir.appendingPathComponent("\(name)__hardware_original.png"))
            // 对照：色卡用改之前的高光处理（解码不少曝、不按传感器封顶）再冲一张，metrics.py 逐块比较色差
            if name.hasPrefix("chart_") && !name.contains("iso"), let original = styles.first(where: { $0.id == FilmStyle.original.id }) {
                let oldHeadroom = RAWDeveloper.headroomEV, oldSensor = ImagePipeline.useSensorHeadroom
                RAWDeveloper.headroomEV = 0
                ImagePipeline.useSensorHeadroom = false
                defer { RAWDeveloper.headroomEV = oldHeadroom; ImagePipeline.useSensorHeadroom = oldSensor }
                let res = try developer.develop(dng: dng, look: look(original, store: store, grain: false), biasEV: 0, crop: 1,
                                                settings: settings, encode: false)
                let outName = "\(name)__original_old.png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": "原片 改之前（对照）", "styleID": FilmStyle.original.id + ".old",
                            "file": outName, "monochrome": false])
            }
            // 对照：暗室拍屏幕用改之前的自动亮度（截断时不保护高光）再冲一张
            if name.hasPrefix("screen_dark"), let original = styles.first(where: { $0.id == FilmStyle.original.id }) {
                let old = AutoExposure.darkClipMix
                AutoExposure.darkClipMix = 0
                defer { AutoExposure.darkClipMix = old }
                let res = try developer.develop(dng: dng, look: look(original, store: store, grain: false), biasEV: 0, crop: 1,
                                                settings: settings, encode: false)
                let outName = "\(name)__original_old.png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": "原片 改之前（对照）", "styleID": FilmStyle.original.id + ".old",
                            "file": outName, "monochrome": false])
            }
            // 对照：等色相渐变和天空渐变用改之前的减淡方式（线性 RGB 里直接朝白点减淡，不保持 Oklab 色相）再冲一张
            if name == "hue_ramps" || name == "sky_gradient", let original = styles.first(where: { $0.id == FilmStyle.original.id }) {
                let old = ImagePipeline.keepPerceptualHue
                ImagePipeline.keepPerceptualHue = false
                defer { ImagePipeline.keepPerceptualHue = old }
                let res = try developer.develop(dng: dng, look: look(original, store: store, grain: false), biasEV: 0, crop: 1,
                                                settings: settings, encode: false)
                let outName = "\(name)__original_old.png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": "原片 改之前（对照）", "styleID": FilmStyle.original.id + ".old",
                            "file": outName, "monochrome": false])
            }
            // 柔光 / 光晕：同一场景再出一张“关掉”的（做前后对比），原片再出一张“开到 35%”的演示
            if glowScenes.contains(name) {
                for style in styles {
                    let isOriginal = style.id == FilmStyle.original.id
                    let optics: Float = isOriginal ? 0.35 : 0
                    let res = try developer.develop(dng: dng, look: look(style, store: store, grain: false, optics: optics),
                                                    biasEV: 0, crop: 1, settings: settings, encode: false)
                    let safe = isOriginal ? "original"
                        : style.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
                    let outName = "\(name)__\(safe)__\(isOriginal ? "optics35" : "off").png"
                    try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                    log.append(["scene": name + (isOriginal ? "_optics35" : "_off"), "style": style.name,
                                "styleID": style.id, "file": outName, "monochrome": style.isMonochrome])
                }
            }
        }
        // 真实相机文件（文件夹里 truth.json 没列出的 DNG，例如公开的 iPhone 15 Pro Max 样片）：
        // 原片 + 几个风格出图，并记录苹果解码器输出的高光数值（看传感器到顶的地方是不是 1.0、有没有偏粉）
        let listed = Set(truth.compactMap { $0["file"] as? String })
        let extra = (try FileManager.default.contentsOfDirectory(atPath: inDir.path))
            .filter { $0.lowercased().hasSuffix(".dng") && !listed.contains($0) }.sorted()
        // 诊断：苹果解码器对“等色相渐变”的原始输出（线性 P3，白平衡用拍摄时的值），每 1/4 档一个点。
        // 用来分清高光里的色相偏移是解码器本身就有，还是本 App 的曲线 / LUT 造成的（metrics.py 读进明细）
        if let scene = truth.first(where: { ($0["file"] as? String) == "hue_ramps.dng" }),
           let regions = scene["regions"] as? [[String: Any]],
           let raw = CIRAWFilter(imageData: try Data(contentsOf: inDir.appendingPathComponent("hue_ramps.dng")),
                                 identifierHint: "com.adobe.raw-image") {
            RAWDeveloper.configure(raw, settings: settings)
            raw.scaleFactor = 0.5
            // 解码时少曝 0 / 1 / 2 档各取一份：看解码器的“每通道截在 1.0”是不是在少曝以后就没有了
            for ev in [0, -1, -2] {
            raw.exposure = Float(ev)
            if let img = raw.outputImage {
                let ext = img.extent.integral
                let w = Int(ext.width), h = Int(ext.height)
                var buf = [Float](repeating: 0, count: w * h * 4)
                GPU.makeContext().render(img, toBitmap: &buf, rowBytes: w * 16, bounds: ext, format: .RGBAf,
                                         colorSpace: ColorSpaces.linearP3)
                var dump: [String: Any] = ["note": "苹果解码器输出（线性 P3），按档位采样", "size": [w, h]]
                for r in regions {
                    guard let rname = r["name"] as? String, let rect = r["rect"] as? [Int], rect.count == 4,
                          let st = r["stops"] as? [Double], st.count == 2 else { continue }
                    // truth 的坐标是全尺寸、左上角原点；解码图是半尺寸，渲染缓冲区第一行就是图像最上面一行
                    let y0 = rect[1] / 2, y1 = max(y0 + 1, rect[3] / 2)
                    var pts: [[Double]] = []
                    var t = st[0]
                    while t <= st[1] + 1e-6 {
                        let x = min(w - 1, max(0, Int((t - st[0]) / (st[1] - st[0]) * Double(w - 1) + 0.5)))
                        var acc = SIMD3<Double>(0, 0, 0)
                        for y in y0..<min(y1, h) {
                            let i = 4 * (y * w + x)
                            acc += SIMD3<Double>(Double(buf[i]), Double(buf[i + 1]), Double(buf[i + 2]))
                        }
                        acc /= Double(max(1, min(y1, h) - y0))
                        pts.append([t, acc.x, acc.y, acc.z])
                        t += 0.25
                    }
                    dump[rname] = pts
                }
                let data = try JSONSerialization.data(withJSONObject: dump, options: [.sortedKeys])
                let suffix = ev == 0 ? "" : "_m\(-ev)"
                try data.write(to: outDir.appendingPathComponent("decoded_hue_ramps\(suffix).json"))
            }
            }
        }

        let realStyles = styles.filter { [FilmStyle.original.id].contains($0.id) || ["Portra 400", "Velvia 50", "Tri-X 400", "Early iPhone"].contains($0.name) }
        for file in extra {
            let name = "real_" + (file as NSString).deletingPathExtension
            let dng = try Data(contentsOf: inDir.appendingPathComponent(file))
            var stats: [String: Any] = [:]
            if let raw = CIRAWFilter(imageData: dng, identifierHint: "com.adobe.raw-image") {
                let baseline = raw.baselineExposure
                RAWDeveloper.configure(raw, settings: settings)
                raw.scaleFactor = 0.25
                if let img = raw.outputImage {
                    let ext = img.extent.integral
                    let w = Int(ext.width), h = Int(ext.height)
                    var buf = [Float](repeating: 0, count: w * h * 4)
                    let ctx = GPU.makeContext()
                    ctx.render(img, toBitmap: &buf, rowBytes: w * 16, bounds: ext, format: .RGBAf, colorSpace: ColorSpaces.linearP3)
                    var mx = SIMD3<Float>(0, 0, 0)
                    var lum: [Float] = []
                    lum.reserveCapacity(w * h)
                    for i in 0..<(w * h) {
                        let p = SIMD3<Float>(buf[4 * i], buf[4 * i + 1], buf[4 * i + 2])
                        mx = simd_max(mx, p)
                        lum.append(max(p.x, max(p.y, p.z)))
                    }
                    let sorted = lum.sorted()
                    let thr = sorted[Int(Double(sorted.count - 1) * 0.995)]
                    var top = SIMD3<Float>(0, 0, 0); var nTop: Float = 0
                    for i in 0..<(w * h) where lum[i] >= thr {
                        top += SIMD3<Float>(buf[4 * i], buf[4 * i + 1], buf[4 * i + 2]); nTop += 1
                    }
                    top /= max(nTop, 1)
                    // 少曝 2 档解码（×4 换回同一尺度）：看解码器截断前真实数值到多高
                    var mx2 = SIMD3<Float>(0, 0, 0)
                    raw.exposure = -2
                    if let img2 = raw.outputImage {
                        var buf2 = [Float](repeating: 0, count: w * h * 4)
                        ctx.render(img2, toBitmap: &buf2, rowBytes: w * 16, bounds: ext, format: .RGBAf, colorSpace: ColorSpaces.linearP3)
                        for i in 0..<(w * h) {
                            mx2 = simd_max(mx2, 4 * SIMD3<Float>(buf2[4 * i], buf2[4 * i + 1], buf2[4 * i + 2]))
                        }
                    }
                    stats = ["decodedMax": [mx.x, mx.y, mx.z], "decodedMaxHeadroom2": [mx2.x, mx2.y, mx2.z], "top05Mean": [top.x, top.y, top.z],
                             "p99_5MaxChannel": thr, "p50MaxChannel": sorted[sorted.count / 2],
                             "baselineExposure": baseline, "size": [w, h]]
                }
            }
            // 额外用同一张公开 DNG 比较两种现场测光的冲洗路径。拍摄本身没有重新选点。
            if let baseline = stats["baselineExposure"] as? Float,
               let original = realStyles.first(where: { $0.id == FilmStyle.original.id }) {
                for spot in [false, true] {
                    let meter = LiveMetering(enabled: true, spot: spot, manual: false)
                    var live = settings
                    live.autoBrightness = meter.automatic
                    live.cameraMetered = meter.automatic
                    let bias = meter.pipelineBias(0)
                    let result = try developer.develop(dng: dng, look: look(original, store: store, grain: false),
                        biasEV: bias, crop: 1, settings: live, scale: 0.5, encode: false)
                    let delta = result.report.autoEV + bias - baseline
                    print("LIVE_METER", name, spot, baseline, delta)
                    if spot { XCTAssertEqual(delta, -1.0 / 3, accuracy: 0.01) }
                    else { XCTAssertLessThanOrEqual(delta, -0.16) }
                    let suffix = spot ? "spot" : "normal"
                    try writePNG(result.image, to: outDir.appendingPathComponent("\(name)__live_\(suffix).png"))
                }
            }
            if let original = realStyles.first(where: { $0.id == FilmStyle.original.id }) {
                let result = try developer.develop(dng: dng, look: look(original, store: store, grain: false),
                    biasEV: 0, crop: 1, settings: liveSettings, scale: 0.5, encode: false)
                try writePNG(result.image, to: outDir.appendingPathComponent("\(name)__live_hardware.png"))
            }
            for style in realStyles {
                // 原片和 Portra 400 全尺寸（检查 1200 万像素大图的渲染），其他半尺寸（模拟器里全尺寸一张约 2 分钟）
                let full = style.id == FilmStyle.original.id || style.name == "Portra 400"
                let res = try developer.develop(dng: dng, look: look(style, store: store, grain: false), biasEV: 0, crop: 1,
                                                settings: settings, scale: full ? 1 : 0.5, encode: false)
                let safe = style.id == FilmStyle.original.id ? "original" : style.name.replacingOccurrences(of: " ", with: "_")
                let outName = "\(name)__\(safe).png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": style.name, "styleID": style.id, "file": outName,
                            "monochrome": style.isMonochrome, "decodedStats": stats,
                            "wbGains": [res.wbGains.x, res.wbGains.y, res.wbGains.z]])
            }
            // 对照：改之前的高光处理（解码不少曝、按解码后的最大通道判断“快到顶”），和这一版逐张比较
            for style in realStyles where style.id == FilmStyle.original.id || style.name == "Portra 400" {
                let oldHeadroom = RAWDeveloper.headroomEV, oldSensor = ImagePipeline.useSensorHeadroom
                RAWDeveloper.headroomEV = 0
                ImagePipeline.useSensorHeadroom = false
                defer { RAWDeveloper.headroomEV = oldHeadroom; ImagePipeline.useSensorHeadroom = oldSensor }
                let res = try developer.develop(dng: dng, look: look(style, store: store, grain: false), biasEV: 0, crop: 1,
                                                settings: settings, scale: 0.5, encode: false)
                let safe = style.id == FilmStyle.original.id ? "original" : style.name.replacingOccurrences(of: " ", with: "_")
                let outName = "\(name)__\(safe)_old.png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": style.name + " 改之前（对照）", "styleID": style.id + ".old",
                            "file": outName, "monochrome": false, "decodedStats": stats,
                            "wbGains": [res.wbGains.x, res.wbGains.y, res.wbGains.z]])
            }
            // 对照：Portra 400 关掉柔光和光晕（分清高光变化是光学效果还是胶片曲线造成的）
            if let portra = realStyles.first(where: { $0.name == "Portra 400" }) {
                let res = try developer.develop(dng: dng, look: look(portra, store: store, grain: false, optics: 0), biasEV: 0, crop: 1,
                                                settings: settings, scale: 0.5, encode: false)
                let outName = "\(name)__Portra_400_nooptics.png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": "Portra 400 无柔光光晕", "styleID": portra.id + ".nooptics", "file": outName,
                            "monochrome": false, "decodedStats": stats,
                            "wbGains": [res.wbGains.x, res.wbGains.y, res.wbGains.z]])
            }
        }

        // 带颗粒的一组（看颗粒是否正常、有没有色块）
        if let s = truth.first(where: { ($0["file"] as? String) == "chart_D65.dng" }), let file = s["file"] as? String {
            let dng = try Data(contentsOf: inDir.appendingPathComponent(file))
            for style in styles where style.defaults.grain > 0.001 {
                let res = try developer.develop(dng: dng, look: look(style, store: store, grain: true), biasEV: 0, crop: 1,
                                                settings: settings, encode: false)
                let outName = "chart_D65_grain__\(style.name.replacingOccurrences(of: " ", with: "_")).png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": "chart_D65_grain", "style": style.name, "styleID": style.id, "file": outName,
                            "monochrome": style.isMonochrome])
            }
        }
        // 对比拍摄集（compare-set/<场景>/app.dng，见 docs/shooting-list.md）：用这一版的代码重新冲洗，给盲测和差距报告用。
        // 风格默认只冲原片；环境变量 ZS_COMPARE_STYLES 可以加风格名（逗号分隔）。半尺寸（约 300 万像素，手机屏幕看足够）。
        let env = ProcessInfo.processInfo.environment
        if let cmp = env["ZS_COMPARE_DIR"], FileManager.default.fileExists(atPath: cmp) {
            let root = URL(fileURLWithPath: cmp, isDirectory: true)
            let cmpOut = outDir.appendingPathComponent("compare", isDirectory: true)
            try FileManager.default.createDirectory(at: cmpOut, withIntermediateDirectories: true)
            let extraNames = (env["ZS_COMPARE_STYLES"] ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            let cmpStyles = styles.filter { $0.id == FilmStyle.original.id || extraNames.contains($0.name) }
            var cmpSettings = settings
            cmpSettings.fileFormat = .jpeg
            let scenes = (try FileManager.default.contentsOfDirectory(atPath: root.path)).sorted()
            for scene in scenes {
                let dngURL = root.appendingPathComponent(scene).appendingPathComponent("app.dng")
                guard FileManager.default.fileExists(atPath: dngURL.path) else { continue }
                let dng = try Data(contentsOf: dngURL)
                for style in cmpStyles {
                    let res = try developer.develop(dng: dng, look: look(style, store: store, grain: true), biasEV: 0, crop: 1,
                                                    settings: cmpSettings, scale: 0.5, encode: true)
                    let safe = style.id == FilmStyle.original.id ? "original" : style.name.replacingOccurrences(of: " ", with: "_")
                    let outName = "\(scene)__\(safe).jpg"
                    if let data = res.encoded {
                        try data.write(to: cmpOut.appendingPathComponent(outName))
                    }
                    log.append(["scene": "compare_" + scene, "style": style.name, "styleID": style.id,
                                "file": "compare/" + outName, "monochrome": style.isMonochrome])
                }
            }
        }

        let meta: [String: Any] = ["outputs": log, "styleProblems": loaded.problems,
                                   "kernels": KernelLibrary.kernels != nil,
                                   "decoder": RAWDecoderInfo.current ?? "",
                                   "styles": styles.map { ["id": $0.id, "name": $0.name, "category": "\($0.category)"] }]
        let json = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: outDir.appendingPathComponent("outputs.json"))
    }
}
