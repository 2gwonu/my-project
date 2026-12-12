import Foundation

/// 解析后的 3D LUT（.cube）。数据按原文件精度以 32 位浮点保存，红色变化最快（与 CIColorCube 要求一致）。
struct CubeLUT {
    var title: String?
    let size: Int
    let domainMin: SIMD3<Float>
    let domainMax: SIMD3<Float>
    let values: [Float]          // size³ × RGB
    let isMonochrome: Bool       // 所有输出都几乎没有色度 → 黑白 LUT
    var resampledFrom: Int?      // 尺寸超过 64 时被降采样，记录原尺寸（会在界面上明确提示）
    var upsampledFrom: Int? = nil // 尺寸小于 33 时被平滑升采样，记录原尺寸（会在界面上明确提示）
}

enum CubeLUTError: LocalizedError {
    case empty
    case tooLarge
    case oneDimensional
    case missingSize
    case unsupportedSize(Int)
    case badNumber(line: Int)
    case countMismatch(expected: Int, actual: Int)
    case invalidDomain
    case notCubeFile

    var errorDescription: String? {
        switch self {
        case .empty: return "文件是空的。"
        case .tooLarge: return "文件太大，不像是正常的 LUT 文件。"
        case .oneDimensional: return "这是 1D LUT（只含曲线），本 App 只支持 3D LUT。"
        case .missingSize: return "没有找到 LUT_3D_SIZE，可能不是 3D LUT 或文件已损坏。"
        case .unsupportedSize(let n): return "LUT 尺寸 \(n) 不受支持（应在 2–256 之间）。"
        case .badNumber(let line): return "第 \(line) 行的数据无法识别为数字。"
        case .countMismatch(let e, let a): return "颜色数据数量不对：应有 \(e) 行，实际有 \(a) 行。"
        case .invalidDomain: return "DOMAIN_MIN / DOMAIN_MAX 设置无效。"
        case .notCubeFile: return "请选择扩展名为 .cube 的 3D LUT 文件。"
        }
    }
}

enum CubeLUTParser {
    /// CIColorCube 可靠支持的最大尺寸。更大的 LUT 会被三线性降采样到 64，并在界面上提示。
    static let maxNativeSize = 64

    /// 小于这个尺寸的 LUT 网格太稀（例如 G'MIC 网站提供的 .cube 是 13³），
    /// CIColorCube 只做三线性插值，在平滑渐变（天空、肤色）里会留下可见的折线/色带。
    /// 因此先用“逐轴单调三次插值”升采样到 33³ 再交给 CIColorCube：
    ///   · 曲面经过原始每一个格点 —— LUT 本身的颜色不变，不增加任何“细节”；
    ///   · 一阶导数连续 —— 格点之间是平滑曲线，而不是折线；
    ///   · 单调、不过冲（Fritsch–Carlson）—— 不会凭空产生原数据没有的亮度反转或色彩。
    /// 33³ 网格上三线性插值与该平滑曲面的误差远小于 8 位输出的 1/255。
    static let minSmoothSize = 33

    private static let limit = 300_000_000
    private static let chunk = 256 * 1024

    static func parse(url: URL) throws -> CubeLUT {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard try file.seekToEnd() < UInt64(limit) else { throw CubeLUTError.tooLarge }
        try file.seek(toOffset: 0)
        return try parseChunks { try file.read(upToCount: chunk) ?? Data() }
    }

    static func parse(data: Data) throws -> CubeLUT {
        guard data.count < limit else { throw CubeLUTError.tooLarge }
        var offset = data.startIndex
        return try parseChunks {
            let end = min(offset + chunk, data.endIndex)
            defer { offset = end }
            return data[offset..<end]
        }
    }

    private static func parseChunks(read: () throws -> Data) throws -> CubeLUT {
        var size = 0
        var has1D = false
        var title: String?
        var dmin = SIMD3<Float>(0, 0, 0)
        var dmax = SIMD3<Float>(1, 1, 1)
        var values: [Float] = []
        var line = 1

        var rows = 0
        var maxChroma: Float = 0
        var axis: [Int] = []
        var width = 0

        // 只保留降采样插值会访问的格点，每轴最多 128 个。仍检查所有行。
        func configure(_ n: Int) throws {
            guard (2...256).contains(n) else { throw CubeLUTError.unsupportedSize(n) }
            guard rows == 0 else { throw CubeLUTError.badNumber(line: line) }
            size = n
            axis = Array(0..<n)
            width = n
            if n > maxNativeSize {
                axis = Array(repeating: -1, count: n)
                let scale = Float(n - 1) / Float(maxNativeSize - 1)
                width = 0
                for i in 0..<maxNativeSize {
                    let k = min(Int(Float(i) * scale), n - 2)
                    for j in k...k+1 where axis[j] == -1 {
                        axis[j] = width
                        width += 1
                    }
                }
            }
            values.reserveCapacity(width * width * width * 3)
        }

        func consume(_ bytes: inout [CChar]) throws {
            let total = bytes.count
            bytes.append(0) // strtof 需要终止符
            defer { bytes.removeAll(keepingCapacity: true) }
            try bytes.withUnsafeMutableBufferPointer { buf in
                guard let base = buf.baseAddress else { throw CubeLUTError.empty }
                var i = 0

                func skipToLineEnd() {
                    while i < total && base[i] != 10 && base[i] != 13 { i += 1 }
                }

                while i < total {
                    let c = base[i]
                    if c == 10 { line += 1; i += 1; continue }               // \n
                    if c == 13 || c == 32 || c == 9 { i += 1; continue }     // \r 空格 tab
                    if c == 35 { skipToLineEnd(); continue }                  // # 注释
                    // UTF-8 BOM
                    if UInt8(bitPattern: c) == 0xEF { i += 1; continue }
                    if UInt8(bitPattern: c) == 0xBB || UInt8(bitPattern: c) == 0xBF { i += 1; continue }

                    let isNumberStart = (c >= 48 && c <= 57) || c == 45 || c == 43 || c == 46
                    if isNumberStart {
                        guard size > 0 else { throw CubeLUTError.missingSize }
                        guard rows < size * size * size else {
                            throw CubeLUTError.countMismatch(expected: size * size * size, actual: rows + 1)
                        }
                        var rgb = SIMD3<Float>()
                        for component in 0..<3 {
                            while i < total && (base[i] == 32 || base[i] == 9) { i += 1 }
                            if i >= total || base[i] == 10 || base[i] == 13 { throw CubeLUTError.badNumber(line: line) }
                            let start = base + i
                            var end: UnsafeMutablePointer<CChar>? = nil
                            let v = strtof(start, &end)
                            guard let e = end, e > start else { throw CubeLUTError.badNumber(line: line) }
                            guard v.isFinite else { throw CubeLUTError.badNumber(line: line) }
                            rgb[component] = v
                            i = e - base
                        }
                        maxChroma = max(maxChroma, rgb.max() - rgb.min())
                        if axis[rows % size] >= 0 && axis[(rows / size) % size] >= 0 && axis[rows / (size * size)] >= 0 {
                            values.append(rgb.x)
                            values.append(rgb.y)
                            values.append(rgb.z)
                        }
                        rows += 1
                        skipToLineEnd()
                        continue
                    }

                    // 关键字行
                    let lineStart = i
                    skipToLineEnd()
                    let text = String(decoding: UnsafeRawBufferPointer(start: base + lineStart, count: i - lineStart),
                                      as: UTF8.self)
                    let parts = text.split(whereSeparator: { $0 == " " || $0 == "\t" })
                    guard let keyword = parts.first?.uppercased() else { continue }
                    let numbers = parts.dropFirst().compactMap { Float($0) }
                    switch keyword {
                    case "TITLE":
                        let t = text.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        title = t.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    case "LUT_3D_SIZE":
                        guard let n = parts.dropFirst().first.flatMap({ Int($0) }) else { throw CubeLUTError.missingSize }
                        try configure(n)
                    case "LUT_1D_SIZE":
                        has1D = true
                    case "DOMAIN_MIN":
                        guard numbers.count >= 3 else { throw CubeLUTError.invalidDomain }
                        dmin = SIMD3(numbers[0], numbers[1], numbers[2])
                    case "DOMAIN_MAX":
                        guard numbers.count >= 3 else { throw CubeLUTError.invalidDomain }
                        dmax = SIMD3(numbers[0], numbers[1], numbers[2])
                    case "LUT_3D_INPUT_RANGE":
                        guard numbers.count >= 2 else { throw CubeLUTError.invalidDomain }
                        dmin = SIMD3(repeating: numbers[0])
                        dmax = SIMD3(repeating: numbers[1])
                    default:
                        break   // 其他关键字（如 LUT_1D_INPUT_RANGE）忽略
                    }
                }
            }

        }

        var bytes: [CChar] = []
        var count = 0
        while true {
            let block = try read()
            if block.isEmpty { break }
            count += block.count
            guard count < limit else { throw CubeLUTError.tooLarge }
            for byte in block {
                bytes.append(CChar(bitPattern: byte))
                if bytes.count >= chunk && (byte == 10 || byte == 13) { try consume(&bytes) }
                guard bytes.count < chunk * 4 else { throw CubeLUTError.tooLarge }
            }
        }
        guard count > 0 else { throw CubeLUTError.empty }
        if !bytes.isEmpty { try consume(&bytes) }
        if has1D { throw CubeLUTError.oneDimensional }
        guard size > 0 else { throw CubeLUTError.missingSize }
        guard (2...256).contains(size) else { throw CubeLUTError.unsupportedSize(size) }
        let expected = size * size * size
        guard rows == expected else {
            throw CubeLUTError.countMismatch(expected: expected, actual: rows)
        }
        guard dmax.x > dmin.x, dmax.y > dmin.y, dmax.z > dmin.z else { throw CubeLUTError.invalidDomain }

        var lut = CubeLUT(title: title, size: size, domainMin: dmin, domainMax: dmax,
                          values: values, isMonochrome: maxChroma < 0.012, resampledFrom: nil)
        if size > maxNativeSize {
            lut = resample(lut, to: maxNativeSize, axis: axis, width: width)
        } else if size < minSmoothSize {
            lut = upsampleSmooth(lut, to: minSmoothSize)
        }
        return lut
    }

    // MARK: - 平滑升采样（单调三次 Hermite，逐轴可分离）

    /// 把 size³ 的 LUT 升采样到 n³：依次沿 R、G、B 三个轴做一维单调三次插值。
    static func upsampleSmooth(_ lut: CubeLUT, to n: Int) -> CubeLUT {
        var values = lut.values
        var dims = (lut.size, lut.size, lut.size)
        for axis in 0..<3 {
            (values, dims) = resampleAxis(values, dims, axis: axis, to: n)
        }
        var out = CubeLUT(title: lut.title, size: n, domainMin: lut.domainMin, domainMax: lut.domainMax,
                          values: values, isMonochrome: lut.isMonochrome, resampledFrom: nil)
        out.upsampledFrom = lut.size
        return out
    }

    /// 沿一个轴（0 = R，1 = G，2 = B）重采样。数据布局：3 × (r + nR·(g + nG·b))，红色变化最快。
    private static func resampleAxis(_ v: [Float], _ d: (Int, Int, Int), axis: Int,
                                     to n: Int) -> ([Float], (Int, Int, Int)) {
        var nd = d
        let src: Int
        switch axis {
        case 0: src = d.0; nd.0 = n
        case 1: src = d.1; nd.1 = n
        default: src = d.2; nd.2 = n
        }
        var out = [Float](repeating: 0, count: nd.0 * nd.1 * nd.2 * 3)

        // 每个输出位置落在哪一段、段内位置 t（格点间距按 1 计）
        let scale = Float(src - 1) / Float(n - 1)
        var seg = [Int](repeating: 0, count: n)
        var frac = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let x = Float(i) * scale
            let k = min(Int(x), src - 2)
            seg[i] = k
            frac[i] = min(max(x - Float(k), 0), 1)
        }

        @inline(__always) func index(_ r: Int, _ g: Int, _ b: Int, _ dims: (Int, Int, Int)) -> Int {
            3 * (r + dims.0 * (g + dims.1 * b))
        }
        @inline(__always) func coords(_ k: Int, _ a: Int, _ b: Int) -> (Int, Int, Int) {
            switch axis {
            case 0: return (k, a, b)
            case 1: return (a, k, b)
            default: return (a, b, k)
            }
        }

        let others: (Int, Int)
        switch axis {
        case 0: others = (d.1, d.2)
        case 1: others = (d.0, d.2)
        default: others = (d.0, d.1)
        }
        let count1 = others.0, count2 = others.1

        var line = [Float](repeating: 0, count: src)
        var slope = [Float](repeating: 0, count: src)
        for a in 0..<count1 {
            for b in 0..<count2 {
                for c in 0..<3 {
                    for k in 0..<src {
                        let p = coords(k, a, b)
                        line[k] = v[index(p.0, p.1, p.2, d) + c]
                    }
                    monotoneSlopes(line, &slope)
                    for i in 0..<n {
                        let k = seg[i], t = frac[i]
                        let t2 = t * t, t3 = t2 * t
                        let h00 = 2 * t3 - 3 * t2 + 1
                        let h10 = t3 - 2 * t2 + t
                        let h01 = -2 * t3 + 3 * t2
                        let h11 = t3 - t2
                        let y = h00 * line[k] + h10 * slope[k] + h01 * line[k + 1] + h11 * slope[k + 1]
                        let p = coords(i, a, b)
                        out[index(p.0, p.1, p.2, nd) + c] = y
                    }
                }
            }
        }
        return (out, nd)
    }

    /// Fritsch–Carlson 单调斜率：保证每一段插值不超出两端格点的范围。
    private static func monotoneSlopes(_ y: [Float], _ m: inout [Float]) {
        let n = y.count
        guard n >= 2 else { return }
        var delta = [Float](repeating: 0, count: n - 1)
        for k in 0..<(n - 1) { delta[k] = y[k + 1] - y[k] }
        m[0] = delta[0]
        m[n - 1] = delta[n - 2]
        if n > 2 {
            for k in 1..<(n - 1) {
                m[k] = (delta[k - 1] * delta[k] <= 0) ? 0 : (delta[k - 1] + delta[k]) * 0.5
            }
        }
        for k in 0..<(n - 1) {
            if delta[k] == 0 {
                m[k] = 0
                m[k + 1] = 0
                continue
            }
            let alpha = m[k] / delta[k]
            let beta = m[k + 1] / delta[k]
            if alpha < 0 { m[k] = 0 }
            if beta < 0 { m[k + 1] = 0 }
            let s = alpha * alpha + beta * beta
            if s > 9 {
                let tau = 3 / s.squareRoot()
                m[k] = tau * alpha * delta[k]
                m[k + 1] = tau * beta * delta[k]
            }
        }
    }

    /// 三线性降采样（仅用于超过 64 的 LUT）
    private static func resample(_ lut: CubeLUT, to n: Int, axis: [Int], width: Int) -> CubeLUT {
        let src = lut.size
        let s = Float(src - 1) / Float(n - 1)
        var out = [Float](repeating: 0, count: n * n * n * 3)
        func at(_ r: Int, _ g: Int, _ b: Int, _ c: Int) -> Float {
            lut.values[3 * (axis[r] + width * (axis[g] + width * axis[b])) + c]
        }
        for b in 0..<n {
            let fb = Float(b) * s
            let b0 = min(Int(fb), src - 2), tb = fb - Float(b0)
            for g in 0..<n {
                let fg = Float(g) * s
                let g0 = min(Int(fg), src - 2), tg = fg - Float(g0)
                for r in 0..<n {
                    let fr = Float(r) * s
                    let r0 = min(Int(fr), src - 2), tr = fr - Float(r0)
                    for c in 0..<3 {
                        let c00 = at(r0, g0, b0, c) * (1 - tr) + at(r0 + 1, g0, b0, c) * tr
                        let c10 = at(r0, g0 + 1, b0, c) * (1 - tr) + at(r0 + 1, g0 + 1, b0, c) * tr
                        let c01 = at(r0, g0, b0 + 1, c) * (1 - tr) + at(r0 + 1, g0, b0 + 1, c) * tr
                        let c11 = at(r0, g0 + 1, b0 + 1, c) * (1 - tr) + at(r0 + 1, g0 + 1, b0 + 1, c) * tr
                        let v0 = c00 * (1 - tg) + c10 * tg
                        let v1 = c01 * (1 - tg) + c11 * tg
                        out[3 * (r + n * (g + n * b)) + c] = v0 * (1 - tb) + v1 * tb
                    }
                }
            }
        }
        return CubeLUT(title: lut.title, size: n, domainMin: lut.domainMin, domainMax: lut.domainMax,
                       values: out, isMonochrome: lut.isMonochrome, resampledFrom: lut.size)
    }
}
