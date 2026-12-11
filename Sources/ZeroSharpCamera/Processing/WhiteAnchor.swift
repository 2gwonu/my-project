import Foundation

/// 白色锚定：让画面里大片的白色表面（白墙、白柜门、白纸、白布）拍出来是白的，而不是灰的。
///
/// 原理：相机测光只知道“反射了多少光”，分不清“灰墙”和“光线暗一点的白墙”，
/// 按平均亮度定曝光时，白色房间会被拍成灰色（反射式测光的老问题；摄影师会手动加曝光）。
/// 人眼不会这样：视觉研究里的“亮度锚定”（Gilchrist 等，1999）——视野里最亮的一大块表面被看成白色，
/// 其他东西按它来比。所以站在白色房间里，眼睛看到的墙是白的。
///
/// 做法：在测光小图（约 192 像素长边）里找“白色表面”：
///  1. 接近中性：按亮度归一后的 Oklab 色度 < 0.025（白和浅灰；日落的橙色云、草地的绿色不算）；
///  2. 平整：5×5 邻域里明暗起伏 < 0.15 档（墙、柜门、纸是平的；石头、草地、树叶有纹理不算）；
///  3. 成片：先去掉零碎的点（3×3 开运算），只算面积 ≥ 画面 1% 的连通块（草地里零星的亮点不算）；
///     （只看没到顶、并且不比画面最亮处暗 3 档以上的像素）
///  4. 亮：在这些“中性、平整、成片”的表面里，以它们自己最亮的一批（第 90 百分位）为参照，往下 1 档以内的算白色表面；
///     参照本身要接近整幅画面的最亮处（第 99 百分位）：差 1 档以内完全算，差 2 档以上不算，中间平滑过渡。
///  2026-12-11 改第 4 条：以前直接以整幅画面的第 99 百分位为参照、往下 1 档。你反馈“同一个地方有时亮有时暗”：
///  用你厨房的原片模拟稍微挪一下构图（裁掉 15%、随机平移 12 次），柜门反光、灯这类小亮点进出画面会让参照忽高忽低，
///  白色面积在 2%–15% 之间跳，提亮量差 1.07 档；改后白色面积 26%–29%，差 0.10 档。
///  FiveK 312 张和修图师平均的误差 0.479 → 0.479 档（不变差）。
/// 这些白色表面合计占画面 3% 起开始生效、15% 完全生效；
/// 并且它们的实际亮度要像“被室内灯或日光照亮的白色表面”（2.5 cd/m² 起生效、10 cd/m² 完全生效，400–1500 cd/m² 以上逐渐不做，
/// 那是户外强光，原来的按绝对亮度定中灰已经处理了）——几乎全黑的屋子里不触发，暗处保持暗。
/// 门槛的依据：CIE 191:2010 把 5 cd/m² 以上算作明视觉（视锥细胞为主，颜色和明暗的判断和白天一样），
/// 以 5 cd/m² 为中点（一半生效），上下各 1 档过渡：2.5 cd/m² 以下是中间视觉，人眼看到的是“暗下来的房间”，不提亮；
/// 10 cd/m² 以上完全生效。
/// 2026-12-11 试过 1–5 cd/m²（5 以上就全开）：你实拍说“有点亮、不真实”。傍晚、灯光偏暗的屋子（白墙 2–5 cd/m²）
/// 被提成白天一样的白墙，人眼看到的是偏暗的房间。按你的 6 张复算：傍晚的白墙 124–180 → 90–157/255。
/// 最早是 6–20 cd/m²：真机实测（iPhone 15 Pro，阴天傍晚的室内，白墙 2.4–7.3 cd/m²，人眼看是白墙）几乎都不触发，
/// 白墙冲成 91–126/255 的灰色，同一份 RAW 系统相册冲出来是 175–190。FiveK 312 张：改前 0.480、改后 0.479 档（不变差）。
/// 户外强光（400–1500 cd/m² 以上）另有一条：白色占画面 40% 起开始、70% 完全生效（雪地、白沙滩）。
/// 反射式测光把雪拍成灰色是老问题；FiveK 里这类图（白色占一半以上的户外强光）4 张有 3 张提亮后更接近修图师，
/// 总体误差不变（0.4806 档）；零散的白云、户外白墙面积不够，不触发。
/// 生效时把它们的亮度提到约 200/255（和系统相机拍白墙接近），但不超过“保住高光”允许的最大曝光，最多提亮 1.5 档。
///
/// 用 MIT-Adobe FiveK 的 312 张专业样片检验：触发 11 张，和 5 位修图师平均选择的误差 0.483 → 0.480 档（没有变差）；
/// 日落云彩、虚化的草地这类“又大又平的亮区”不再被误认成白墙。
enum WhiteAnchor {
    static let gridLong = 192
    static let chromaMax: Float = 0.025
    static let bandStops: Float = 1.0
    /// 只看不比画面最亮处暗 3 档以上的像素（太暗的表面不可能被看成白色，也省计算）
    static let candidateFloorStops: Float = 3.0
    /// 白色表面的参照：中性、平整、成片区域亮度的第 90 百分位
    static let referenceQuantile: Float = 0.9
    /// 参照离画面最亮处多远还算“最亮的表面”：1 档以内完全算，2 档以上不算
    static let topNear: Float = 1.0, topFar: Float = 2.0
    static let textureMax: Float = 0.15
    static let minBlob: Float = 0.01
    static let area0: Float = 0.03, area1: Float = 0.15
    static let cd0: Float = 2.5, cd1: Float = 10, cd2: Float = 400, cd3: Float = 1500
    /// 户外强光下的白色面积要求（雪地、白沙滩）
    static let brightArea0: Float = 0.4, brightArea1: Float = 0.7
    static let targetEncoded: Float = 200.0 / 255.0
    static let maxLift: Float = 1.5

    struct Result {
        /// 白色表面占画面的比例
        var fraction: Float
        /// 白色表面的亮度（输入数据的刻度，中位数）
        var level: Float
        /// 这批表面是不是画面里最亮的表面（0…1，见第 4 条）
        var topWeight: Float = 1
    }

    /// - Parameters:
    ///   - rgba: 线性 Display P3 的 RGBA 浮点像素，width × height
    ///   - whiteLevel: 传感器（或视频）白点
    static func find(rgba: [Float], width: Int, height: Int, whiteLevel: Float) -> Result? {
        guard width > 0, height > 0, width * height * 4 == rgba.count else { return nil }
        // 1. 块平均缩到约 192 像素长边（纹理判断的尺度和检验时一致）
        let factor = max(1, Int((Float(max(width, height)) / Float(gridLong)).rounded()))
        let w = width / factor, h = height / factor
        guard w >= 16, h >= 16 else { return nil }
        let n = w * h
        var rgb = [SIMD3<Float>](repeating: .zero, count: n)
        var clipped = [Bool](repeating: false, count: n)
        let clipLevel = whiteLevel * 0.97
        let inv = 1 / Float(factor * factor)
        for y in 0..<h {
            for x in 0..<w {
                var s = SIMD3<Float>(repeating: 0)
                var clip = false
                for dy in 0..<factor {
                    let row = (y * factor + dy) * width
                    for dx in 0..<factor {
                        let i = 4 * (row + x * factor + dx)
                        let p = SIMD3<Float>(rgba[i], rgba[i + 1], rgba[i + 2])
                        if max(p.x, max(p.y, p.z)) >= clipLevel { clip = true }
                        s += p
                    }
                }
                rgb[y * w + x] = s * inv
                clipped[y * w + x] = clip
            }
        }
        let luma = SIMD3<Float>(0.2289746, 0.6917385, 0.0792869)
        var lum = [Float](repeating: 0, count: n)
        var logY = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let v = max((rgb[i] * luma).sum(), 1e-6)
            lum[i] = v
            logY[i] = log2f(v)
        }
        // 最亮处：没到顶的像素的第 99 百分位
        let unclipped = (0..<n).filter { !clipped[$0] }.map { lum[$0] }.sorted()
        guard unclipped.count >= 20 else { return nil }
        let top = unclipped[min(unclipped.count - 1, Int((0.99 * Float(unclipped.count - 1)).rounded()))]
        let lower = top * exp2f(-candidateFloorStops)

        // 2. 局部明暗起伏（5×5，边缘按最近像素延伸）
        let r = 2
        var cand = [Bool](repeating: false, count: n)
        for y in 0..<h {
            for x in 0..<w {
                let i = y * w + x
                let v = lum[i]
                guard !clipped[i], v >= lower else { continue }
                // 色度（按亮度归一后看颜色）
                let c = rgb[i] / v * 0.5
                let lab = PreviewColorModel.oklab(ColorMath.p3ToSRGB(c))
                guard (lab.y * lab.y + lab.z * lab.z).squareRoot() < chromaMax else { continue }
                var s1: Float = 0, s2: Float = 0
                for dy in -r...r {
                    let yy = min(max(y + dy, 0), h - 1)
                    for dx in -r...r {
                        let xx = min(max(x + dx, 0), w - 1)
                        let l = logY[yy * w + xx]
                        s1 += l
                        s2 += l * l
                    }
                }
                let k = Float((2 * r + 1) * (2 * r + 1))
                let m = s1 / k
                let sd = max(s2 / k - m * m, 0).squareRoot()
                cand[i] = sd < textureMax
            }
        }
        // 3. 3×3 开运算（先腐蚀再膨胀）去掉零碎的点
        func erode(_ a: [Bool]) -> [Bool] {
            var o = [Bool](repeating: false, count: n)
            for y in 0..<h {
                for x in 0..<w where a[y * w + x] {
                    var all = true
                    outer: for dy in -1...1 {
                        for dx in -1...1 {
                            let yy = y + dy, xx = x + dx
                            // 边界外按“不是”处理（和 scipy 的 binary_opening 默认一致）
                            if yy < 0 || yy >= h || xx < 0 || xx >= w || !a[yy * w + xx] { all = false; break outer }
                        }
                    }
                    o[y * w + x] = all
                }
            }
            return o
        }
        func dilate(_ a: [Bool]) -> [Bool] {
            var o = [Bool](repeating: false, count: n)
            for y in 0..<h {
                for x in 0..<w where a[y * w + x] {
                    for dy in -1...1 {
                        for dx in -1...1 {
                            let yy = y + dy, xx = x + dx
                            if yy >= 0 && yy < h && xx >= 0 && xx < w { o[yy * w + xx] = true }
                        }
                    }
                }
            }
            return o
        }
        let opened = dilate(erode(cand))
        // 4. 连通块（8 邻接），只留面积 ≥ 1% 的
        var labelOf = [Int32](repeating: -1, count: n)
        var bigMembers = [Int]()
        let minSize = Int((minBlob * Float(n)).rounded(.up))
        var stack = [Int]()
        for start in 0..<n where opened[start] && labelOf[start] < 0 {
            var members = [Int]()
            stack.append(start)
            labelOf[start] = 1
            while let p = stack.popLast() {
                members.append(p)
                let py = p / w, px = p % w
                for dy in -1...1 {
                    for dx in -1...1 {
                        let yy = py + dy, xx = px + dx
                        guard yy >= 0, yy < h, xx >= 0, xx < w else { continue }
                        let q = yy * w + xx
                        if opened[q] && labelOf[q] < 0 {
                            labelOf[q] = 1
                            stack.append(q)
                        }
                    }
                }
            }
            if members.count >= minSize { bigMembers += members }
        }
        guard bigMembers.count >= 20 else { return Result(fraction: 0, level: top, topWeight: 0) }
        // 5. 以这些表面自己最亮的一批为参照，往下 1 档以内的算白色表面
        let bigLevels = bigMembers.map { lum[$0] }.sorted()
        let ref = bigLevels[min(bigLevels.count - 1, Int((referenceQuantile * Float(bigLevels.count - 1)).rounded()))]
        let keepLevels = bigLevels.filter { $0 >= ref * exp2f(-bandStops) }
        guard keepLevels.count >= 20 else { return Result(fraction: 0, level: top, topWeight: 0) }
        let level = keepLevels[keepLevels.count / 2]
        let topWeight = ColorMath.smoothstep(-topFar, -topNear, log2f(max(ref, 1e-9) / max(top, 1e-9)))
        return Result(fraction: Float(keepLevels.count) / Float(n), level: level, topWeight: topWeight)
    }

    /// 白色锚定后的曝光（只往亮的方向改）。
    /// - Parameters:
    ///   - ev: 原来算出的曝光
    ///   - evHi: “保住高光”允许的最大曝光（第 99.5 百分位落在约 90% 白）
    ///   - frameEV100: 拍摄 EV100（没有时不做：判断不了白色表面的实际亮度）
    ///   - normalEV: 曝光正常时这条处理链的提亮量（RAW 0.5，取景视频 0），用来把数据换算成实际亮度
    static func lifted(ev: Float, evHi: Float, result: Result?, whiteLevel: Float, contrast: Float,
                       frameEV100: Float?, normalEV: Float) -> Float {
        guard let result, let ev100 = frameEV100, ev100.isFinite, result.level > 0 else { return ev }
        let area = ColorMath.smoothstep(area0, area1, result.fraction)
        guard area > 0.001 else { return ev }
        // 实际亮度（cd/m²）：正常曝光时中灰（18% 反射）落在 0.18 / 2^normalEV；
        // 测光公式 L = 2^EV100 × K / 100（K = 12.5）对应中灰
        let cd = result.level * exp2f(normalEV) / 0.18 * exp2f(ev100) / 8
        let l = log2f(max(cd, 1e-3))
        let outdoor = ColorMath.smoothstep(log2f(cd2), log2f(cd3), l)
        let lit = ColorMath.smoothstep(log2f(cd0), log2f(cd1), l) * (1 - outdoor)
        // 户外强光：只有白色占画面一大半（雪地、白沙滩）才提亮；零散的白云、白墙不动
        let snow = outdoor * ColorMath.smoothstep(brightArea0, brightArea1, result.fraction)
        let weight = max(area * lit, snow) * result.topWeight
        guard weight > 0.001 else { return ev }
        // 让白色表面落在约 200/255 的曝光
        let target = ColorMath.srgbToLinear(targetEncoded)
        var evWhite: Float = 8
        var e: Float = -4
        while e <= 8 {
            let g = exp2f(e)
            if ToneCurve(contrast: contrast, white: whiteLevel * g).display(result.level * g) >= target {
                evWhite = e
                break
            }
            e += 1.0 / 32.0
        }
        let lift = min(max(min(evWhite, evHi) - ev, 0), maxLift)
        return ev + weight * lift
    }
}
