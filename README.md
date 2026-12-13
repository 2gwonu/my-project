# 零锐化相机

面向 iPhone 15 Pro 的原生 iOS 17+ 相机重写。参考版本为 [ec9bdaf](https://github.com/2gwonu/my-project/commit/ec9bdafa5fd539cd76a45a7d19ea9c240d271c5a)。从该版本继承 17 个原始 .cube 资源和其来源说明。Swift 实现、渲染、界面和测试重新编写。

## 相机数据流

- 物理镜头使用 AVFoundation 设备发现。1× 与 2× 共享主摄传感器，2× 在两条图像路径中使用中心裁切。超广角可以手动用于近摄。
- 会话队列拥有硬件状态、切换、取景帧时间戳和拍摄请求。连续测光使用设备 AE，广域高光保护根据短时平滑的亮部覆盖率缓慢调节。点测光独立使用设备测光区域。曝光锁定或手动模式停止额外的高光测光调整。EV 作为硬件曝光偏置输入一次。
- Bayer RAW 使用可用像素格式发起单张 RAW 请求。主摄可选 48MP ProRAW，实际尺寸由设备及系统决定。缺少 Bayer RAW 的前置提供界面标记的系统图像回退。
- DNG 白平衡、黑电平、基准曝光和色彩配置由系统解码器处理。解码禁用可控的锐化、细节增强、降噪与局部色调映射。解码时降一档，线性处理中补一档，用于为解码保留高光余量。随后在扩展线性 sRGB 工作空间用高光肩部压缩亮区。
- 取景使用 SDR 视频流，成片使用 DNG。二者共用裁切和 LUT，RAW 高光肩部只用于线性 RAW，但输入端的设备色调、几何校正和系统白平衡仍可能有差异。为此取景默认套一条“对齐成片”的亮度曲线：每拍一张 Bayer RAW（连续测光、后置镜头），取按快门前最近一次取景帧和成片未套滤镜画面的 13 个亮度分位数，配对成单调曲线，与历史按 6:4（首张）/ 4:6 加权；单点偏离直线最多 0.12（sRGB 编码亮度），中位数相差超过 0.25 视为曝光变过、不学。只按亮度缩放，颜色比例不变。1× 与 2× 共用一条，ProRAW 单独一条。测光、斑马纹仍用相机原始取景帧。设置中可关闭或重新学习。做法沿用旧版 ec9bdaf 的取景自动校准（亮度部分），真机效果未验证。照片在独立队列冲洗，编码后先在本地写入，然后尝试存到系统相册。
- 17 个 LUT 以其中的 RGB 通道数据应用于 sRGB 编码域。取景页的滤镜缩略图取自同一帧未套滤镜的画面。对高光较早到顶的 LUT，在映射前压缩最亮一段输入，减少白色过早合并；除此之外各 LUT 保持原设计的明暗，不做统一的中间调归一（2026-12-13 按用户对比图选择：上一版的归一让各滤镜比原片暗 0.1～0.34 档，白色最高只到 80% 而发灰）。重新实现的光晕、扩散和高光柔光在线性光计算，颗粒对亮度与输出尺寸有响应。

## 迁移核对

| 旧版区域 | 当前重写分支 | 仍需处理 |
| --- | --- | --- |
| 会话、三摄、变焦、前置、近摄 | 独立物理设备、2× 中心裁切、捏合变焦、前置、手选超广角近摄 | 自动微距、弱光和切换真机验证、各镜头格式选择策略 |
| 测光与曝光 | 连续、长按区域、取消、锁定、手动、硬件 EV，近似高光保护 | 稳定性及传感器同步实测、场景自适应和各镜头标定 |
| 白平衡 | 自动、锁定、手动色温/色调、预设，依赖设备及 DNG 配置 | 混光、肤色、ColorChecker 与三摄一致性量测 |
| RAW 成像 | 独立冲洗、共享裁切和 SDR 输出、零额外锐化 | 解码器余量及色偏实测、传感器/镜头校准、取景对片校准的颜色部分与真机验证 |
| 风格与资源 | 17 个原 LUT、原片、导入、重命名、删除、强度记忆、颗粒/扩散/柔光/光晕 | 原生负片/反转/黑白材质、旧版逐风格默认参数、完整胶片对照 |
| 取景与操控 | Metal、实时 LUT、网格、水平仪、直方图、峰值、斑马纹、计时、画幅、音量键触发 | 真机画面方向和触点校验、系统相机控制键验证、性能/发热测量 |
| 文件和兼容性 | JPEG、HEIF、DNG、拍摄记录、应用内相册、DNG 重新冲洗、部分旧设置、旧导入目录与旧相册记录读取 | 定位、前置镜像设置、完整旧参数迁移及低空间策略 |
| 测试与构建 | 新 XCTest、可重建合成 DNG、模拟器报告流程、XcodeGen/未签名 IPA 流程 | 旧版 32 项测试与 208 项指标的行为等价覆盖、iPhone 15 Pro 三摄实拍、Instruments |

## LUT 来源

16 个胶片模拟来自 G’MIC Film Emulation HaldCLUT（Pat David 等 / RawTherapee Film Simulation Collection）。旧工程将 64³、8 位格点无损转换为 .cube，数组与源文件注释逐字节保留。Early iPhone 文件按旧项目所述来自 Notebookcheck 对 iPhone 7、6s、6s Plus 和第一代 SE 的色卡样张拟合。更多原始来源与说明见 [旧版 README](https://github.com/2gwonu/my-project/blob/ec9bdafa5fd539cd76a45a7d19ea9c240d271c5a/README.md#五内置的胶片风格)。

## 构建和验证

GitHub Actions 使用 macOS/Xcode，生成工程后运行模拟器测试、编译设备 Release、打包未签名 IPA。构建产物中的 IPA 需要由侧载工具签名。成像产物保留输入 DNG、测试日志、输出 JPEG 和报告。

本地资源检查可使用 `python3 Tools/imaging-tests/fixtures.py --verify-luts`。生成的 DNG 是确定性的合成信号。模拟器中成功冲洗合成 DNG 与真实样片冲洗、真机采集是三种不同的验证。当前仓库没有 iPhone 15 Pro 三摄真机数据。

## 公开技术对照

- Halide 的 Process Zero 公开说明使用单帧及其独立冲洗方向。这里通过 Apple 的 RAW 捕获接口实现单帧路径，处理细节由本工程定义。 [Process Zero](https://www.lux.camera/introducing-process-zero-for-iphone/)
- Apple 将 Bayer RAW 与 Apple ProRAW 分列描述。App 通过运行时格式能力决定可用模式。CIRAWFilter 的曝光、基准曝光、阴影曲线、对比度、去噪、细节增强、色域映射和镜头校正各自独立。这里显式关闭可控的锐化、结构和局部色调增强，保留系统的输入 profile、DNG 白平衡及基准曝光。 [RAW / ProRAW](https://developer.apple.com/documentation/avfoundation/capturing-photos-in-raw-and-apple-proraw-formats) · [CIRAWFilter](https://developer.apple.com/documentation/coreimage/cirawfilter)
- Lightroom 的相机公开资料提供自动模式和专业参数的交互参照。ProCamera 与 NOMO 的公开产品页分别提供专业手动操作与胶片模拟的产品参照。 [Lightroom](https://helpx.adobe.com/lightroom/mobile/add-and-capture-photos/capture-photos/capture-photos-in-auto-mode.html) · [ProCamera](https://apps.apple.com/us/app/procamera-raw-manual-camera/id694647259) · [NOMO CAM](https://apps.apple.com/us/app/nomo-cam-point-and-shoot/id1362548649)
- 检查的公开 RAW 索引中未找到标明 iPhone 15 Pro 的三摄组合。合成 DNG 夹具单独标识。 [raw.pixls.us](https://raw.pixls.us/)
