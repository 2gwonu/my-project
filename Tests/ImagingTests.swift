import XCTest
import CoreImage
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
    private func look(_ style: FilmStyle, store: LUTStore, grain: Bool, optics: Float? = nil) -> LookParameters {
        let a = style.defaults
        return LookParameters(lut: store.baked(for: style, adjustments: a, useNative: true),
                              grain: grain ? a.grain : 0,
                              grainSize: a.grainSize,
                              halation: optics ?? a.halation,
                              bloom: optics ?? a.bloom,
                              vignette: a.vignette,
                              exposureEV: a.exposure,
                              contrast: a.contrast,
                              saturation: a.saturation,
                              temperature: a.temperature)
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
        let developer = RAWDeveloper()
        var log: [[String: Any]] = []
        let styleScenes: Set<String> = ["chart_D65", "ramp", "room_lit", "chart_D65_iso6400", "glow_night", "glow_window"]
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
                let safe = style.id == FilmStyle.original.id ? "original"
                    : style.name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: " ", with: "_")
                let outName = "\(name)__\(safe).png"
                try writePNG(res.image, to: outDir.appendingPathComponent(outName))
                log.append(["scene": name, "style": style.name, "styleID": style.id, "file": outName,
                            "ms": ms, "monochrome": style.isMonochrome,
                            "wbGains": [res.wbGains.x, res.wbGains.y, res.wbGains.z],
                            "wbNeutral": res.wbNeutral.map { [$0.x, $0.y] } ?? []])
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
        let meta: [String: Any] = ["outputs": log, "styleProblems": loaded.problems,
                                   "kernels": KernelLibrary.kernels != nil,
                                   "decoder": RAWDecoderInfo.current ?? "",
                                   "styles": styles.map { ["id": $0.id, "name": $0.name, "category": "\($0.category)"] }]
        let json = try JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys])
        try json.write(to: outDir.appendingPathComponent("outputs.json"))
    }
}
