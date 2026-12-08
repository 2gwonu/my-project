import Foundation

struct ImportedLUTRecord: Codable, Identifiable {
    let id: String
    var name: String
    let fileName: String
    let added: Date
}

/// 风格列表：内置（App 包里的 LUTs/ 文件夹）+ 导入（App 自己的 Application Support 目录）
enum StyleLibrary {

    static var importedDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("ImportedLUTs", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private static var indexURL: URL { importedDirectory.appendingPathComponent("index.json") }

    static func loadRecords() -> [ImportedLUTRecord] {
        guard let data = try? Data(contentsOf: indexURL),
              let records = try? JSONDecoder().decode([ImportedLUTRecord].self, from: data) else { return [] }
        return records
    }

    static func saveRecords(_ records: [ImportedLUTRecord]) {
        if let data = try? JSONEncoder().encode(records) {
            try? data.write(to: indexURL, options: .atomic)
        }
    }

    /// 读取全部风格。耗时操作，请在后台线程调用。
    static func loadAll(store: LUTStore) -> (styles: [FilmStyle], problems: [String]) {
        var styles: [FilmStyle] = [.original]
        var problems: [String] = []
        let bundled = loadBundled(store: store)
        styles += bundled.styles
        problems += bundled.problems
        let imported = loadImported(store: store)
        styles += imported.styles
        problems += imported.problems
        return (sorted(styles), problems)
    }

    static func sorted(_ styles: [FilmStyle]) -> [FilmStyle] {
        styles.sorted {
            if $0.category.sortOrder != $1.category.sortOrder {
                return $0.category.sortOrder < $1.category.sortOrder
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    static func loadBundled(store: LUTStore) -> (styles: [FilmStyle], problems: [String]) {
        guard let root = Bundle.main.resourceURL?.appendingPathComponent("LUTs", isDirectory: true),
              FileManager.default.fileExists(atPath: root.path) else { return ([], []) }
        var styles: [FilmStyle] = []
        var problems: [String] = []
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        var urls: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension.lowercased() == "cube" { urls.append(url) }
        }
        for url in urls {
            let name = url.deletingPathExtension().lastPathComponent
            let relative = url.path.replacingOccurrences(of: root.path, with: "")
            let id = "bundle:" + relative
            do {
                let lut = try CubeLUTParser.parse(url: url)
                store.set(lut, for: id)
                let resolved = FilmStyleDefaults.resolve(fileName: name, isMonochrome: lut.isMonochrome)
                var style = FilmStyle(id: id, name: name, category: resolved.category,
                                      source: .bundled(url), defaults: resolved.values)
                style.isMonochrome = lut.isMonochrome
                style.note = note(for: lut)
                style.nickname = resolved.nickname
                styles.append(style)
                // 原生版：作为单独的风格加在旁边，原来的风格完全不动
                if !lut.isMonochrome, let film = NativeFilm.preset(forFileName: name) {
                    let nativeID = id + "#native"
                    store.set(lut, for: nativeID)
                    var n = FilmStyle(id: nativeID, name: name + " 原生", category: resolved.category,
                                      source: .bundled(url), defaults: resolved.values)
                    n.nickname = resolved.nickname.map { $0 + "·原生" }
                    n.native = film
                    n.note = "原生版：胶片影调曲线直接作用在 RAW 的场景数据上，高光按胶片的方式滚降到白；颜色与普通版同源。"
                    styles.append(n)
                }
            } catch {
                problems.append("\(url.lastPathComponent)：\(error.localizedDescription)")
            }
        }
        return (styles, problems)
    }

    static func loadImported(store: LUTStore) -> (styles: [FilmStyle], problems: [String]) {
        var styles: [FilmStyle] = []
        var problems: [String] = []
        for record in loadRecords() {
            let url = importedDirectory.appendingPathComponent(record.fileName)
            let id = "import:" + record.id
            do {
                let lut = try CubeLUTParser.parse(url: url)
                store.set(lut, for: id)
                styles.append(makeImportedStyle(id: id, name: record.name, url: url, lut: lut))
            } catch {
                problems.append("\(record.name)：\(error.localizedDescription)")
            }
        }
        return (styles, problems)
    }

    private static func makeImportedStyle(id: String, name: String, url: URL, lut: CubeLUT) -> FilmStyle {
        let resolved = FilmStyleDefaults.resolve(fileName: name, isMonochrome: lut.isMonochrome)
        let matchedPreset = FilmStyleDefaults.presets.contains { p in
            p.match.contains { (" " + FilmStyleDefaults.normalize(name) + " ").contains(" " + $0 + " ") }
        }
        let values = (matchedPreset || lut.isMonochrome) ? resolved.values : FilmStyleDefaults.fallbackImported
        var style = FilmStyle(id: id, name: name, category: .imported, source: .imported(url), defaults: values)
        style.isMonochrome = lut.isMonochrome
        style.note = note(for: lut)
        return style
    }

    private static func note(for lut: CubeLUT) -> String? {
        if let from = lut.resampledFrom {
            return "原始尺寸 \(from)³ 超过 64³，已平滑降采样到 64³ 使用。"
        }
        if let from = lut.upsampledFrom {
            return "原始网格 \(from)³ 较稀，已用单调三次插值平滑升采样到 \(lut.size)³（经过原始每个格点，不增加细节，只消除折线）。"
        }
        return nil
    }

    /// 从「文件」App 导入 .cube。失败会抛出带中文说明的错误，不会闪退。
    static func importLUT(from url: URL, store: LUTStore) throws -> FilmStyle {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        guard url.pathExtension.lowercased() == "cube" else { throw CubeLUTError.notCubeFile }
        let data = try Data(contentsOf: url)
        let lut = try CubeLUTParser.parse(data: data)

        let uuid = UUID().uuidString
        let fileName = uuid + ".cube"
        let dest = importedDirectory.appendingPathComponent(fileName)
        try data.write(to: dest, options: .atomic)

        let name = url.deletingPathExtension().lastPathComponent
        var records = loadRecords()
        records.append(ImportedLUTRecord(id: uuid, name: name, fileName: fileName, added: Date()))
        saveRecords(records)

        let id = "import:" + uuid
        store.set(lut, for: id)
        return makeImportedStyle(id: id, name: name, url: dest, lut: lut)
    }

    static func rename(styleID: String, to newName: String) {
        guard styleID.hasPrefix("import:") else { return }
        let uuid = String(styleID.dropFirst("import:".count))
        var records = loadRecords()
        if let i = records.firstIndex(where: { $0.id == uuid }) {
            records[i].name = newName
            saveRecords(records)
        }
    }

    static func delete(styleID: String, store: LUTStore) {
        guard styleID.hasPrefix("import:") else { return }
        let uuid = String(styleID.dropFirst("import:".count))
        var records = loadRecords()
        if let i = records.firstIndex(where: { $0.id == uuid }) {
            let url = importedDirectory.appendingPathComponent(records[i].fileName)
            try? FileManager.default.removeItem(at: url)
            records.remove(at: i)
            saveRecords(records)
        }
        store.remove(id: styleID)
    }
}
