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

    static func parse(url: URL) throws -> CubeLUT {
        let data = try Data(contentsOf: url)
        return try parse(data: data)
    }

    static func parse(data: Data) throws -> CubeLUT {
        guard !data.isEmpty else { throw CubeLUTError.empty }
        guard data.count < 300_000_000 else { throw CubeLUTError.tooLarge }

        var bytes = [CChar](repeating: 0, count: data.count + 1)
        data.withUnsafeBytes { raw in
            for i in 0..<raw.count { bytes[i] = CChar(bitPattern: raw[i]) }
        }
        let total = data.count

        var size = 0
        var has1D = false
        var title: String?
        var dmin = SIMD3<Float>(0, 0, 0)
        var dmax = SIMD3<Float>(1, 1, 1)
        var values: [Float] = []
        var line = 1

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
                    if size > 0 && values.isEmpty {
                        values.reserveCapacity(size * size * size * 3)
                    }
                    for _ in 0..<3 {
                        while i < total && (base[i] == 32 || base[i] == 9) { i += 1 }
                        if i >= total || base[i] == 10 || base[i] == 13 { throw CubeLUTError.badNumber(line: line) }
                        let start = base + i
                        var end: UnsafeMutablePointer<CChar>? = nil
                        let v = strtof(start, &end)
                        guard let e = end, e > start else { throw CubeLUTError.badNumber(line: line) }
                        guard v.isFinite else { throw CubeLUTError.badNumber(line: line) }
                        values.append(v)
                        i = e - base
                    }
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
                    size = n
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

        if has1D { throw CubeLUTError.oneDimensional }
        guard size > 0 else { throw CubeLUTError.missingSize }
        guard (2...256).contains(size) else { throw CubeLUTError.unsupportedSize(size) }
        let expected = size * size * size
        guard values.count == expected * 3 else {
            throw CubeLUTError.countMismatch(expected: expected, actual: values.count / 3)
        }
        guard dmax.x > dmin.x, dmax.y > dmin.y, dmax.z > dmin.z else { throw CubeLUTError.invalidDomain }

        var maxChroma: Float = 0
        for k in 0..<expected {
            let r = values[3 * k], g = values[3 * k + 1], b = values[3 * k + 2]
            maxChroma = max(maxChroma, max(r, max(g, b)) - min(r, min(g, b)))
        }

        var lut = CubeLUT(title: title, size: size, domainMin: dmin, domainMax: dmax,
                          values: values, isMonochrome: maxChroma < 0.012, resampledFrom: nil)
        if size > maxNativeSize {
            lut = resample(lut, to: maxNativeSize)
        }
        return lut
    }

    /// 三线性降采样（仅用于超过 64 的 LUT）
    static func resample(_ lut: CubeLUT, to n: Int) -> CubeLUT {
        let src = lut.size
        let s = Float(src - 1) / Float(n - 1)
        var out = [Float](repeating: 0, count: n * n * n * 3)
        func at(_ r: Int, _ g: Int, _ b: Int, _ c: Int) -> Float {
            lut.values[3 * (r + src * (g + src * b)) + c]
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
