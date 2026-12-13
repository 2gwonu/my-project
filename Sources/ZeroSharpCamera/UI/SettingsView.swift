import SwiftUI

struct SettingsView: View {
    @ObservedObject var model: CameraViewModel
    @ObservedObject var settings: AppSettings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("存储方案", selection: Binding(
                        get: { settings.storagePreset },
                        set: { settings.storagePreset = $0 }
                    )) {
                        ForEach(AppSettings.StoragePreset.allCases) { p in
                            Text(p.title).tag(Optional(p))
                        }
                        if settings.storagePreset == nil {
                            Text("自定义").tag(Optional<AppSettings.StoragePreset>.none)
                        }
                    }
                    .pickerStyle(.segmented)
                    if settings.averagePhotoMB > 0 {
                        HStack {
                            Text("最近平均每张")
                            Spacer()
                            Text(String(format: "%.1f MB", settings.averagePhotoMB)).foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("存储")
                } footer: {
                    Text((settings.storagePreset?.estimate ?? "自定义：按下面的格式、质量、DNG 设置保存。")
                         + "\n\n已经拍的照片：DNG 和照片是存在一起的，单独删不掉；在系统相册「相簿 → 媒体类型 → RAW」里能找到所有带 DNG 的照片，不需要的可以整张删除。")
                }

                Section("保存（详细）") {
                    Picker("文件格式", selection: $settings.fileFormat) {
                        ForEach(OutputFileFormat.allCases) { f in Text(f.title).tag(f) }
                    }
                    VStack(alignment: .leading) {
                        HStack {
                            Text("压缩质量")
                            Spacer()
                            Text("\(Int((settings.quality * 100).rounded()))").foregroundStyle(.secondary)
                        }
                        Slider(value: $settings.quality, in: 0.8...1.0, step: 0.01)
                    }
                    Toggle("同时保存 DNG 原片", isOn: $settings.saveDNG)
                    Picker("输出色彩空间", selection: $settings.outputGamut) {
                        ForEach(OutputGamut.allCases) { g in Text(g.title).tag(g) }
                    }
                }

                Section {
                    Toggle("主摄 4800 万像素（ProRAW）", isOn: $settings.proRAW48)
                } header: {
                    Text("拍摄格式")
                } footer: {
                    Text("关闭（推荐）：单帧 Bayer RAW，1200 万像素，完全不经过苹果的多帧合成和降噪，最接近“零处理”。系统只允许第三方 App 拍 1200 万的 Bayer RAW。\n\n打开：主摄（1x / 2x）改用 Apple ProRAW，4800 万像素，2x 裁切后仍有 1200 万。ProRAW 由系统生成，已经包含苹果的多帧合成和降噪，这部分无法关闭；App 冲洗时仍会关掉局部色调映射、不锐化，曲线、胶片风格、颗粒照常使用。DNG 每张约 50–100MB。超广角和长焦不受影响。")
                }

                Section {
                    HStack {
                        Text("当前解码器版本")
                        Spacer()
                        Text(RAWDecoderInfo.current.map(RAWDecoderInfo.describe) ?? "还没拍过照片")
                            .foregroundStyle(.secondary)
                    }
                    if !RAWDecoderInfo.supported.isEmpty {
                        HStack {
                            Text("系统提供的版本")
                            Spacer()
                            Text(RAWDecoderInfo.supported.map(RAWDecoderInfo.describe).joined(separator: "、"))
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.trailing)
                        }
                    }
                    if RAWDecoderInfo.raw9Available {
                        Toggle("使用 RAW 9 解码（实验）", isOn: $settings.useRAW9)
                    }
                } header: {
                    Text("RAW 解码")
                } footer: {
                    Text(RAWDecoderInfo.raw9Available
                         ? "RAW 9 是苹果在 iOS 27 推出的新解码器：用神经网络同时做去马赛克和降噪，苹果说它更清晰、颜色更准、噪点更少。系统默认不启用，需要 App 主动选择，所以这里默认关闭。\n\n注意：它的降噪是解码器内置的，画面会更“干净”，传感器的自然颗粒会少一些；“色彩降噪”滑块对它无效。锐化、局部色调映射仍然是关闭的。想要最原始的质感就保持关闭；可以各拍几张对比。"
                         : "显示的是最近一次冲洗时苹果 RAW 解码器的版本（App 没有指定，用的是系统默认的版本）。\n\n苹果的 RAW 9 解码器需要 iOS 27，而且系统默认不启用；如果这台手机的系统提供了它，这里会出现开关。")
                }

                Section {
                    Toggle("自动曝光保护（高光与胶片余量）", isOn: $settings.autoBrightness)
                    Toggle("亮处保护（窗户、灯、天空不过曝，整张会变暗）", isOn: $settings.highlightProtect)
                        .disabled(!settings.autoBrightness)
                    SettingSlider(title: "自动白平衡去偏色", value: $settings.wbStrength, range: 0...1)
                    Toggle("肤色去黄（东亚偏好，只对原片）", isOn: $settings.skinDeYellow)
                    SettingSlider(title: "亮度降噪", value: $settings.luminanceNR, range: 0...0.5)
                    SettingSlider(title: "色彩降噪", value: $settings.colorNR, range: 0...1)
                } header: {
                    Text("成片处理")
                } footer: {
                    Text("默认连续整体测光。轻点只对焦并退出点测光，长按按选点连续测光。自动亮度打开时，整体测光以相机为准，点测光只固定减 1/3 档。手动曝光不调整。\n\n亮处保护（默认开）：画面里有窗户、灯、天空、屏幕这些亮处时，打开后会拍摄时少曝一点保住亮处的数据，冲洗时也为亮处把整张照片压暗（最多约 2.5 档），亮处保住层次，但房间、人会跟着变暗。关闭时整张按中间调来定亮度，房间和人是正常亮度，亮处更容易变成一片白。专业修图师平均会为亮处压暗约 0.8 档；手机相机靠“局部色调映射”两头都顾到，这个 App 不做局部处理，只能二选一。需要同时打开自动亮度。\n\n胶片宽容度预留：用负片、黑白负片风格（原生算法）时，拍摄再统一少曝光 0.7 档、冲洗时补回，传感器在高光里多记录 0.7 档，胶片“慢慢变白”的肩部才更明显。和亮处保护合计：ISO 400 以下最多少曝光 2 档，400–800 最多 1.5 档，800 以上 1 档，1600 以上 0.5 档，3200 以上 0.3 档。反转片不预留。长按点测光时不生效。\n\n始终关闭：锐化、细节增强、局部色调映射、HDR。亮度降噪越低颗粒越自然；色彩降噪用于去掉彩色噪点。\n\n自动白平衡去偏色：系统的自动白平衡在室内暖光、阴天时会故意留一点色偏，照片容易偏黄。App 会在画面里找“本来应该是灰/白”的地方，把剩下的色偏去掉一部分（只是一组全局增益，不做局部处理；找不到可信的灰色时自动减弱或不校正）。0 = 完全用拍摄时的白平衡；默认 70% 保留一点光线氛围。只在白平衡“自动”时生效；锁定、预设、手动色温请点取景框上方的 WB 按钮。\n\n肤色去黄（默认开，只对原片）：研究里中国、日本观察者都偏好偏红一点、不偏黄的肤色（偏好中心约 45.7°）；准确还原的肤色约 50°，正好在不讨喜的一端。打开后只把比偏好中心更黄的肤色往中心收一部分，明度和浓淡不变；暖光下本来就偏红的肤色、灰色和很鲜艳的橙色不动。这是按颜色的整体调整，同样颜色的木地板、沙滩也会略微去黄。没有提亮皮肤（那要找脸做局部处理）。想要完全准确的颜色就关掉。")
                }

                Section {
                    Toggle("太近时提示微距", isOn: $settings.autoMacro)
                    Toggle("手动对焦时显示峰值对焦", isOn: $settings.focusPeaking)
                    Picker("画幅", selection: $settings.aspect) {
                        ForEach(FrameAspect.allCases) { Text($0.rawValue).tag($0) }
                    }
                    Picker("定时自拍", selection: $settings.selfTimer) {
                        Text("关").tag(0)
                        Text("3 秒").tag(3)
                        Text("10 秒").tag(10)
                    }
                    Toggle("记录拍摄地点", isOn: $settings.saveLocation)
                    Toggle("前置摄像头镜像", isOn: $settings.mirrorFront)
                } header: {
                    Text("拍摄")
                } footer: {
                    Text("微距：主摄最近只能对焦到十几厘米。靠得更近、主摄对焦停在最近端时，取景框右上角出现白色“微距”按钮；点一下换到超广角（它能对焦到约 2 厘米），倍率不变，从中心裁切保持同样的取景，所以像素较少（约 300 万）、不做插值放大。按钮变黄 = 正在用微距，再点一下（或点镜头按钮、双指变焦）换回主摄。不会自己切换。\n\n画幅：从传感器的 4:3 中心裁切，取景框里裁掉的部分压暗。DNG 原片始终是完整的 4:3。\n\n手动对焦 / ISO / 快门：点取景框下方的 ISO·快门读数。\n\n拍摄地点：默认关。打开后才会申请定位权限，只在使用 App 时定位，位置写进相册里这张照片的信息；关掉立刻停止定位。\n\n前置摄像头：点镜头按钮旁边的翻转按钮。优先拍单帧 Bayer RAW（iOS 27 实测前置也提供，和后置一样零处理）；系统不提供时改拍 ProRAW（含苹果的多帧合成和降噪，关不掉），顶栏会显示是哪一种。前置不能变焦。\n\n前置镜像：打开 = 取景框和照片都像照镜子（默认）；关闭 = 取景框和照片都是别人看到的样子（文字是正的）。两种都是取景框和照片一致。DNG 原片始终是不镜像的真实方向。")
                }

                Section {
                    Toggle("取景框显示颗粒", isOn: $settings.previewGrain)
                    Toggle("显示直方图", isOn: $settings.showHistogram)
                    Toggle("网格线", isOn: $settings.showGrid)
                    Toggle("水平仪", isOn: $settings.showLevel)
                    Toggle("过曝警告（斑马纹）", isOn: $settings.zebra)
                    Toggle("取景自动校准", isOn: $settings.previewCalibration)
                    HStack {
                        Text("已校准样本")
                        Spacer()
                        Text("\(model.calibrationSamples) 张").foregroundStyle(.secondary)
                    }
                    Button("重置取景校准", role: .destructive) { model.resetCalibration() }
                    Toggle("色卡快速校准（拍 3 张色卡）", isOn: $model.chartMode)
                } header: {
                    Text("取景框")
                } footer: {
                    Text("每次拍照后，App 会比较拍照那一刻的取景画面和最终成片，自动修正取景框的亮度与色彩。每颗镜头（包括前置）分开校准；颜色按色相分别校准，所以“只有肤色不一样”这种差别也能修，每颗镜头拍上几张（拍人就拍几张有人的）之后明显接近成片。只改取景框，不改照片。\n\n色卡快速校准：平时很少拍到的颜色（鲜艳的绿、青、紫）要拍很多张才校得准。用电脑或另一台手机全屏显示色卡图片（项目里 docs/calibration-chart.png），打开这个开关，用当前镜头对着屏幕拍 3 张（色卡占满取景框、不反光、别太糊，每张稍微换个角度），一次学全所有颜色。拍够 3 张自动关；顶栏黄色“色卡”标记点一下也能退出。这 3 张只学颜色、不动亮度（色卡的明暗分布和真实照片不一样）。照片照常保存，可以删掉。每颗镜头分开，换镜头再开一次。\n\n很暗的环境里，系统会给取景画面额外提亮（RAW 没有这一步），取景框会比成片亮。App 按光线强弱分别记录这个差别：在某种暗度下拍过一张后，同样暗的地方取景框就和成片一样暗。很暗的地方取景框不显示颜色（那里的颜色只是噪声）。\n\n系统视频流仍有少量无法关闭的处理，取景框只能高度接近成片。")
                }

                Section {
                    Toggle("胶片原生算法（推荐）", isOn: $settings.nativeFilm)
                    NavigationLink("管理导入的 LUT") {
                        LUTManagerView(model: model)
                    }
                    HStack {
                        Text("内置胶片 LUT")
                        Spacer()
                        Text("\(model.bundledLUTCount) 个").foregroundStyle(.secondary)
                    }
                    if !model.styleProblems.isEmpty {
                        ForEach(model.styleProblems, id: \.self) { p in
                            Text(p).font(.caption).foregroundStyle(.orange)
                        }
                    }
                } header: {
                    Text("风格")
                } footer: {
                    Text("原生算法（专业胶片模拟软件的做法）：胶片的影调曲线直接作用在 RAW 的数据上，高光按每款胶片的宽容度平滑过渡到白——负片宽容度大，亮天空、窗外还有层次；反转片宽容度小，高光更“冲”。传感器快过曝的地方不会出现假色（天空发青、亮肤色发黄）。中灰以下的亮度和颜色与经典算法完全一样。\n\n关闭 = 经典算法：先冲成一张普通照片再套 LUT。\n\n老 iPhone 质感和导入的 LUT 始终用经典算法。")
                }

                if let t = model.lastLensTiming {
                    Section {
                        LabeledContent("相机重新配置", value: "\(t.config) 毫秒")
                        LabeledContent("新镜头出画面", value: "\(t.firstFrame) 毫秒")
                        if let steps = model.lastLensSteps {
                            Text(steps)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } header: {
                        Text("上次换镜头耗时")
                    } footer: {
                        Text("从点镜头按钮算起。换镜头还卡的话，把这两个数字告诉 Claude，方便定位是哪一步慢。")
                    }
                }

                if let rows = model.lastDevelopInfo {
                    Section {
                        ForEach(rows.indices, id: \.self) { i in
                            LabeledContent(rows[i].0, value: rows[i].1)
                        }
                    } header: {
                        Text("上一张照片：冲洗耗时、光学防抖")
                    } footer: {
                        Text("从拍到照片存进相册。觉得某张很慢或很暗，拍完马上打开这里截图发给 Claude。")
                    }
                }

                Section("关于") {
                    NavigationLink("画质说明与已知限制") { NotesView() }
                    NavigationLink("致谢") { CreditsView() }
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct SettingSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading) {
            HStack {
                Text(title)
                Spacer()
                Text("\(Int((value * 100).rounded()))%").foregroundStyle(.secondary)
            }
            Slider(value: $value, in: range, step: 0.01)
        }
    }
}

struct NotesView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                note("单帧 Bayer RAW",
                     "只拍单帧 Bayer RAW（不是 ProRAW），不请求系统处理后的照片，因此不会触发 Deep Fusion、Smart HDR 等多帧合成。第三方 App 的 Bayer RAW 最高 1200 万像素。")
                note("2x 镜头",
                     "2x 是主摄中心裁切。Bayer RAW 不包含数码变焦，所以 2x 成片约 300 万像素（2016×1512），App 不做插值放大，以免引入任何“锐化感”。")
                note("零锐化",
                     "CIRAWFilter 的锐化、细节、局部对比度、局部色调映射全部设为 0；整条处理链没有任何锐化、清晰度或结构增强。取景框缩放只用双线性插值。")
                note("不做 HDR",
                     "RAW 解码时 extendedDynamicRangeAmount = 0；保存的 JPEG/HEIC 不带 HDR 增益图，也不复制带 HDR 标记的 Apple MakerNote。偏暗的问题用一个全局曝光自动校正解决。")
                note("精度",
                     "处理链使用 16 位半浮点（RGBAh），工作色彩空间为线性 Display P3（extended）。只在最后一步转换到输出色彩空间并量化为 8 位，量化前加 ±1 LSB 三角分布抖动。")
                note("取景框",
                     "取景框用 MTKView + Core Image 自己绘制，强制 SDR，套用与成片完全相同的处理链。系统视频流仍带有少量无法关闭的降噪等 ISP 处理，而且视频流已经过系统色调曲线，App 只能近似反推回场景数据。因此取景框只能高度接近成片，不能保证 100% 一致；“取景自动校准”会随着拍摄逐步缩小差距。")
                note("全局色调映射",
                     "取景视频流在格式支持时开启 isGlobalToneMappingEnabled = true。Apple 文档说明：默认的 false 允许不同像素使用不同的色调曲线（即局部色调映射），true 才是整幅画面一条全局曲线，所以这里设为 true 才符合“去掉局部色调映射”的目标。RAW 成片不受这个设置影响。")
                note("LUT",
                     "胶片 LUT 是为普通 sRGB 显示参考照片设计的，因此在基础处理完成后、在 sRGB 编码空间中套用；超出 sRGB 色域的颜色会先被平滑映射进来，避免硬裁切。导入 LUT 请选为 Rec.709/sRGB 输入设计的 LUT，给 Log 素材用的 LUT 套上会颜色错误。尺寸超过 64 的 LUT 会被平滑降采样到 64，界面上会提示。")
            }
            .padding(20)
        }
        .navigationTitle("画质说明")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func note(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            Text(text).font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CreditsView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("胶片模拟 LUT").font(.title3.bold())
                Text("内置风格来自 G'MIC 项目（David Tschumperlé 等，GREYC 实验室）网站提供的胶片模拟 HaldCLUT（作者 Pat David 等，与 RawTherapee Film Simulation Collection 同源）。原始文件是 8 位 64³ 的 HaldCLUT 图片，已无损转换为 64³ 的 .cube（数值 = 原始字节 ÷ 255），没有做任何修改。")
                Text("这些 LUT 以 Creative Commons 署名-相同方式共享（CC BY-SA）许可发布，具体条款以下载页面的说明为准。本 App 仅供个人使用，不分发、不商用。")
                Divider()
                Text("链接").font(.headline)
                Link("G'MIC 官网", destination: URL(string: "https://gmic.eu")!)
                Link("RawTherapee 胶片模拟说明（RawPedia）", destination: URL(string: "https://rawpedia.rawtherapee.com/Film_Simulation")!)
                Link("Pat David 的个人网站", destination: URL(string: "https://patdavid.net")!)
                Divider()
                Text("胶片名称（Kodak、Fujifilm、Ilford 等）均为其各自所有者的商标，此处仅用于描述 LUT 模拟的风格，与这些公司无关。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("致谢")
        .navigationBarTitleDisplayMode(.inline)
    }
}
