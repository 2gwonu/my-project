import CoreImage
import Foundation

struct Cube {
    let dimension: Int
    let values: Data
    let minimum: SIMD3<Float>
    let maximum: SIMD3<Float>

    static func read(_ url: URL) throws -> Cube {
        guard let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 24 * 1024 * 1024 else { throw CameraError.invalidLUT }
        return try parse(Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func parse(_ data: Data) throws -> Cube {
        guard let source = String(data: data, encoding: .utf8) else { throw CameraError.invalidLUT }
        var dimension = 0
        var values: [Float] = []
        var minimum = SIMD3<Float>(repeating: 0)
        var maximum = SIMD3<Float>(repeating: 1)
        for rawLine in source.split(whereSeparator: \.isNewline) {
            let line = rawLine.prefix { $0 != "#" }
            let parts = line.split(whereSeparator: \.isWhitespace)
            guard let keyword = parts.first else { continue }
            switch keyword {
            case "TITLE": continue
            case "LUT_3D_SIZE":
                guard dimension == 0, parts.count == 2, let n = Int(parts[1]), (2...64).contains(n) else {
                    throw CameraError.invalidLUT
                }
                dimension = n
                values.reserveCapacity(n * n * n * 4)
            case "DOMAIN_MIN", "DOMAIN_MAX":
                let vector = try triplet(parts.dropFirst())
                if keyword == "DOMAIN_MIN" { minimum = vector } else { maximum = vector }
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
        return Cube(dimension: dimension, values: values.withUnsafeBytes { Data($0) },
                    minimum: minimum, maximum: maximum)
    }

    private static func triplet(_ parts: ArraySlice<Substring>) throws -> SIMD3<Float> {
        let numbers = parts.compactMap { Float($0) }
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
    var protectLUTHighlights = false
}

struct LUTEntry: Identifiable, Codable {
    let id: String
    var name: String
    let fileName: String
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
