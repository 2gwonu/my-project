import Foundation

/// 每张照片拍摄时的信息（用于“重新冲洗”时还原曝光补偿和 2x 裁切）
struct CaptureRecord: Codable {
    let biasEV: Float
    let lens: String
    /// 中心裁切倍数（连续变焦）；旧记录没有这一项，按镜头推算
    var crop: Double? = nil
    let styleName: String
    let hasDNG: Bool
    let date: Date
    /// DNG 无法作为附加资源和 JPEG 合并时，会单独存成一张照片；这里记下它的 ID，供“重新冲洗”读取
    var dngAssetID: String? = nil
    /// 拍摄时实际用到的白平衡校正增益 [r, g, b]；重新冲洗时沿用，保证颜色和原片一致
    var wbGains: [Float]? = nil
    /// 拍摄时实际用到的 RAW 白平衡 [色温 K, 色调]（自动白平衡在 RAW 解码时求解的结果）
    var wbNeutral: [Float]? = nil
    /// 拍摄时是点按测光（成片没有做自动亮度）；重新冲洗时保持一致
    var spotMetered: Bool? = nil
    /// 以快门时的实际处理参数为准，旧版仅记录了点按测光。
    var autoBrightness: Bool? = nil
    var cameraMetered: Bool? = nil
    var hardwareExposure: Bool? = nil
    var protectBrightAreas: Bool? = nil

    func effectiveBrightness(fallback: Bool) -> Bool {
        autoBrightness ?? (spotMetered == true ? false : fallback)
    }

    /// 拍摄时故意少曝的量（EV，≤ 0）；重新冲洗时自动亮度按它判断场景本来的明暗
    var captureOffset: Float? = nil
    /// 画幅（"3:2" 等）；旧记录没有这一项 = 4:3
    var aspect: String? = nil
    /// 成片左右镜像了（前置摄像头 + 镜像）；重新冲洗时保持一致
    var mirrored: Bool? = nil
}

/// 按保存顺序分批写入，新增照片只重写最新一批。原图仍由系统相册管理。
final class CaptureRecordStore {
    private struct Entry: Codable {
        let id: String
        let record: CaptureRecord?
    }

    private let directory: URL
    private let batchSize = 128
    private var lastBatch = 0
    private var batches: [Int: [Entry]] = [:]
    private var index: [String: Int] = [:]
    private(set) var ids: [String] = []
    private var dirty = Set<Int>()
    private var loadFailed = false
    private(set) var storageError: Error?

    init(directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("CaptureRecords"),
         defaults: UserDefaults = .standard) {
        self.directory = directory
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let numbers = files.filter { $0.pathExtension == "json" }
                .compactMap { Int($0.deletingPathExtension().lastPathComponent) }.sorted()
            lastBatch = numbers.last ?? 0
            for number in numbers {
                let data = try Data(contentsOf: file(number))
                let entries = try JSONDecoder().decode([Entry].self, from: data)
                batches[number] = entries
                for entry in entries {
                    ids.append(entry.id)
                    index[entry.id] = number
                }
            }
            ids.reverse()
            // 同一轮连拍可能乱序写入相册。保留同时间记录的原始相对顺序。
            let dates = batches.values.flatMap { $0 }.reduce(into: [String: Date]()) {
                $0[$1.id] = $1.record?.date
            }
            ids.sort { (dates[$0] ?? .distantPast) > (dates[$1] ?? .distantPast) }
            // 旧记录全部写入后再清除旧索引。中途退出可从已写完的批次继续。
            if let old = defaults.stringArray(forKey: "capturedAssetIDs.v1") {
                let records = try defaults.data(forKey: "captureRecords.v1").map {
                    try JSONDecoder().decode([String: CaptureRecord].self, from: $0)
                } ?? [:]
                for id in old.reversed() where index[id] == nil {
                    if batches[lastBatch]?.count == batchSize {
                        try save(lastBatch)
                        lastBatch += 1
                    }
                    append(Entry(id: id, record: records[id]))
                }
                try save(lastBatch)
                defaults.removeObject(forKey: "capturedAssetIDs.v1")
                defaults.removeObject(forKey: "captureRecords.v1")
            }
        } catch {
            loadFailed = true
            storageError = error
        }
    }

    private func file(_ number: Int) -> URL {
        directory.appendingPathComponent("\(number).json")
    }

    private func save(_ number: Int) throws {
        try JSONEncoder().encode(batches[number] ?? []).write(to: file(number), options: .atomic)
    }

    private func append(_ entry: Entry) {
        batches[lastBatch, default: []].append(entry)
        index[entry.id] = lastBatch
        ids.insert(entry.id, at: 0)
    }

    func add(id: String, record: CaptureRecord) {
        if index[id] != nil { remove(id: id) }
        if batches[lastBatch]?.count == batchSize { lastBatch += 1 }
        append(Entry(id: id, record: record))
        var i = 0
        while i + 1 < ids.count,
              let next = self.record(for: ids[i + 1]), next.date > record.date {
            ids.swapAt(i, i + 1)
            i += 1
        }
        persist(lastBatch)
    }

    func remove(id: String) {
        guard let number = index.removeValue(forKey: id) else { return }
        ids.removeAll { $0 == id }
        batches[number]?.removeAll { $0.id == id }
        persist(number)
    }

    private func persist(_ number: Int) {
        // 读取失败时不能用不完整的数据覆盖已有文件。
        guard !loadFailed else { return }
        dirty.insert(number)
        do {
            for batch in dirty.sorted() {
                try save(batch)
                dirty.remove(batch)
            }
            storageError = nil
        } catch {
            storageError = error
        }
    }

    func record(for id: String) -> CaptureRecord? {
        guard let number = index[id] else { return nil }
        return batches[number]?.first { $0.id == id }?.record
    }
}
