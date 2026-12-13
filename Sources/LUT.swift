import CoreImage
import Foundation

enum FilmGroup: String, CaseIterable {
    case negative = "彩色负片"
    case slide = "反转片"
    case mono = "黑白"
    case digital = "复古数码"
    case custom = "自定义"

    static func bundled(_ name: String) -> FilmGroup {
        switch name {
        case "Acros 100", "HP5 Plus 400", "Tri-X 400": return .mono
        case "Astia 100F", "Ektachrome 100VS", "Kodachrome 64", "Provia 100F", "Velvia 50": return .slide
        case "Early iPhone": return .digital
        default: return .negative
        }
    }

    func grain(_ name: String) -> Double {
        switch self {
        case .mono: return name == "Acros 100" ? 0.10 : 0.21
        case .slide: return 0.06
        case .negative: return name == "Portra 800" ? 0.19 : (name.contains("400") ? 0.13 : 0.08)
        case .digital, .custom: return 0
        }
    }
}

struct Cube {
    let dimension: Int
    let values: Data
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>
    let highlightCeiling: Float?

    private(set) var filmGain: Float?

    static func read(_ url: URL, bundled: Bool = false) throws -> Cube {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 24 * 1024 * 1024 else { throw CameraError.invalidLUT }
        var cube = try parse(Data(contentsOf: url, options: .mappedIfSafe))
        if bundled {
            let group = FilmGroup.bundled(url.deletingPathExtension().lastPathComponent)
            cube.filmGain = cube.middleGrayGain(target: group == .negative ? 0.16 : 0.17)
        }
        return cube
    }

    // Invert the neutral LUT response at the print midtone. Only compensate lifts,
    // leaving naturally dense stocks alone. All measurements here are linear Y.
    private func middleGrayGain(target: Float) -> Float {
        func linear(_ code: Float) -> Float {
            code <= 0.04045 ? code / 12.92 : pow((code + 0.055) / 1.055, 2.4)
        }
        return values.withUnsafeBytes { bytes -> Float in
            let stride = (1 + dimension + dimension * dimension) * 16
            var previous: Float = 0
            for i in 0..<dimension {
                func channel(_ c: Int) -> Float {
                    linear(bytes.loadUnaligned(fromByteOffset: stride * i + c * 4, as: Float.self))
                }
                let y = 0.2126 * channel(0) + 0.7152 * channel(1) + 0.0722 * channel(2)
                if y >= target && y > previous {
                    let code = (Float(i - 1) + (target - previous) / (y - previous)) / Float(dimension - 1)
                    return min(1, max(0.5, linear(code) / 0.18))
                }
                previous = y
            }
            return 1
        }
    }

    static func parse(_ data: Data) throws -> Cube {
        guard let source = String(data: data, encoding: .utf8) else { throw CameraError.invalidLUT }
        var dimension = 0
        var values: [Float] = []
        var minimum = SIMD3<Float>(repeating: 0)
        var maximum = SIMD3<Float>(repeating: 1)
        for rawLine in source.utf8.split(whereSeparator: { $0 == 10 || $0 == 13 }) {
            let line = rawLine.prefix { $0 != 35 }
            let parts = line.split { $0 == 32 || $0 == 9 || $0 == 13 }
            guard let first = parts.first else { continue }
            switch String(decoding: first, as: UTF8.self) {
            case "TITLE": continue
            case "LUT_3D_SIZE":
                guard dimension == 0, parts.count == 2, let n = Int(String(decoding: parts[1], as: UTF8.self)), (2...64).contains(n) else {
                    throw CameraError.invalidLUT
                }
                dimension = n
                values.reserveCapacity(n * n * n * 4)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let vector = try triplet(parts.dropFirst())
                if first.elementsEqual("DOMAIN_MIN".utf8) { minimum = vector } else { maximum = vector }
            default:
                guard dimension > 0, values.count < dimension * dimension * dimension * 4 else {
                    throw CameraError.invalidLUT
                }
                let vector = try triplet(parts[...])
                values.append(contentsOf: [vector.x, vector.y, vector.z, 1])
            }
        }
        let range = maximum - minimum
        guard dimension > 0, values.count == dimension * dimension * dimension * 4,
              range.x.isFinite, range.y.isFinite, range.z.isFinite,
              range.x > 0, range.y > 0, range.z > 0 else { throw CameraError.invalidLUT }
        let ceiling = minimum == SIMD3<Float>(repeating: 0) && maximum == SIMD3<Float>(repeating: 1)
            ? neutralHighlightCeiling(values, size: dimension) : nil
        return Cube(dimension: dimension, values: values.withUnsafeBytes { Data($0) },
                    minimum: minimum, maximum: maximum, highlightCeiling: ceiling)
    }

    // Measure where the top of the neutral ramp starts to run out of headroom.
    // Give a normally encoded identity ramp its original white point.
    private static func neutralHighlightCeiling(_ values: [Float], size: Int) -> Float? {
        guard size >= 8 else { return nil }
        let diagonalStride = (1 + size + size * size) * 4
        func peak(_ i: Int) -> Float {
            let start = i * diagonalStride
            return max(values[start], max(values[start + 1], values[start + 2]))
        }
        let white = peak(size - 1)
        guard white >= 0.97 else { return nil }
        let threshold = min(0.985, white - 0.002)
        let endSpan = max(1, (size - 1) / 10)
        let endSlope = (white - peak(size - 1 - endSpan)) * Float(size - 1) / Float(endSpan)
        for i in 1..<size {
            let previous = peak(i - 1)
            let current = peak(i)
            guard previous < threshold, current >= threshold else { continue }
            let crossing = (Float(i - 1) + (threshold - previous) / (current - previous)) / Float(size - 1)
            // A film can flatten its last tones before clipping at full white.
            guard crossing < threshold - 0.015 || endSlope < 0.45 else { return nil }
            let encoded = max(0.85, crossing - 0.028)
            return pow((encoded + 0.055) / 1.055, 2.4)
        }
        return nil
    }

    private static func triplet(_ parts: ArraySlice<String.UTF8View.SubSequence>) throws -> SIMD3<Float> {
        let numbers = parts.compactMap { Float(String(decoding: $0, as: UTF8.self)) }
        guard parts.count == 3, numbers.count == 3, numbers.allSatisfy(\.isFinite) else {
            throw CameraError.invalidLUT
        }
        return SIMD3(numbers[0], numbers[1], numbers[2])
    }
}

struct LookSettings: Codable {
    var strength = 1.0
    var grain = 0.0
    var bloom = 0.0
    var halation = 0.0
    var diffusion = 0.0
}

struct Look {
    var name = "原片"
    var cube: Cube?
    var settings = LookSettings()
}

struct LUTEntry: Identifiable, Codable {
    let id: String
    var name: String
    let fileName: String
    var isBundled: Bool { id.hasPrefix("bundle:") }
    var group: FilmGroup { isBundled ? .bundled(name) : .custom }
}

struct LUTLibrary {
    let directory: URL

    init() {
        directory = URL.applicationSupportDirectory.appendingPathComponent("ImportedLUTs", isDirectory: true)
    }

    var bundled: [LUTEntry] {
        (Bundle.main.urls(forResourcesWithExtension: "cube", subdirectory: "LUTs") ?? []).map {
            LUTEntry(id: "bundle:" + $0.lastPathComponent, name: $0.deletingPathExtension().lastPathComponent,
                     fileName: $0.lastPathComponent)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func imported() throws -> [LUTEntry] {
        let index = directory.appendingPathComponent("index.json")
        guard FileManager.default.fileExists(atPath: index.path) else { return [] }
        return try JSONDecoder().decode([LUTEntry].self, from: Data(contentsOf: index))
    }

    func url(_ entry: LUTEntry) -> URL? {
        guard URL(fileURLWithPath: entry.fileName).lastPathComponent == entry.fileName else { return nil }
        if entry.id.hasPrefix("bundle:") {
            return Bundle.main.resourceURL?.appendingPathComponent("LUTs").appendingPathComponent(entry.fileName)
        }
        return directory.appendingPathComponent(entry.fileName)
    }

    func add(_ source: URL) throws -> (LUTEntry, Cube) {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let cube = try Cube.read(source)
        var entries = try imported()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let id = UUID().uuidString
        let entry = LUTEntry(id: id, name: source.deletingPathExtension().lastPathComponent, fileName: id + ".cube")
        guard let destination = url(entry) else { throw CameraError.invalidLUT }
        try FileManager.default.copyItem(at: source, to: destination)
        entries.append(entry)
        do { try save(entries) } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        return (entry, cube)
    }

    func save(_ entries: [LUTEntry]) throws {
        let data = try JSONEncoder().encode(entries)
        try data.write(to: directory.appendingPathComponent("index.json"), options: .atomic)
    }
}
