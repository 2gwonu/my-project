# 零锐化相机重写迁移清单

基线为 `ec9bdafa5fd539cd76a45a7d19ea9c240d271c5a`。重写分支为 `codex/zero-sharp-camera-rewrite`。下表记录源码与资源状态。硬件验证在文末单列。

| 功能 | 本阶段状态 |
| --- | --- |
| Bayer DNG、48 MP Apple ProRAW、前置 RAW 能力探测 | 保留原会话与动态格式选择。默认 Bayer，主摄可选系统 ProRAW。 |
| 0.5×、1×、2×主摄中心裁切、物理长焦、连续变焦和前置镜像 | 保留镜头切换、格式检查、变焦与画幅入口。3× 物理焦距及切换时延待 iPhone 15 Pro 实测。 |
| 轻点对焦、长按区域测光、取消点测光 | 改写状态切换。轻点和区域变化通知只影响对焦，取消通过读数条。 |
| 连续自动测光、EV、高光保护、曝光锁、ISO 和快门优先、全手动 | 连续测光以设备为基准，新增设备曝光锁。高光保护只写硬件曝光偏差，跳过旧世代和过渡帧。两个余量取最大需求。 |
| 自动、锁定、手动色温与色调、白平衡预设 | 保留系统增益与 DNG 拍摄白平衡的基准路径、弱校正、镜头切换交接。真实混光、亚洲人肤色和跨镜头色差待验证。 |
| 自动微距、手动对焦、峰值、斑马纹、直方图、水平仪、网格 | 保留对应控件、分析分支和设置。 |
| 定时、硬件快门、构图遮罩、画幅与成片裁切 | 保留 SwiftUI 入口、AVFoundation 会话和 RAW 裁切处理。真机硬件快门与方向仍待验证。 |
| JPEG、HEIF、DNG、相册、RAW 再冲洗、曝光和定位记录 | 保留并增加可选的硬件曝光标记。旧记录继续走原曝光规则。 |
| 原片、自定义 LUT 导入与管理、每款参数记忆 | 保留 LUT 解析、资源 ID、默认参数、强度、曝光、对比度、饱和度、色温、暗角调节。 |
| 颗粒、Bloom、Halation、Diffusion、各胶片响应 | 保留 Swift 和 Metal 效果及 LUT 烘焙链。光学扩散仍依赖高光信号和风格触发。 |
| Early iPhone | 保留 33³ LUT、专用烘焙与原 Notebookcheck 色卡拟合署名。新机校准及现场样片比较待完成。 |
| 中文取景界面 | 顶栏保留格式和取景工具。快门旁放置相册与风格，曝光锁、EV、白平衡移到下方。对焦框与点测光标记独立。 |
| 取景与成片 | 保留共同渲染器，移除现场取景的独立自动提亮。配对统计按镜头、画幅、裁切、渲染世代、帧时效和实际曝光筛选。旧亮度校准重新学习，颜色模型迁移。曝光回调的首个生效时间与视频 PTS 换算到同一物理时钟再配对。 |
| 性能与稳定性 | 保留共享 Metal 设备、CIContext、分析小图、捕获上限、异步冲洗与后台保存。设备帧率、发热、快门和内存待 Instruments 测量。 |
| 测试与 IPA | 保留原 32 项 XCTest 和基线文件中的 194 项指标与 XcodeGen 构建。新增帧曝光拒绝与硬件曝光冲洗测试。 |

## 原始 LUT 核对

以下文件均随分支继承。LUT 数据和文件头署名逐字节保留。G'MIC / RawTherapee Film Simulation Collection 的原有署名位于 LUT 文件头。Early iPhone 的样片出处位于原 README。

| LUT | LUT | LUT |
| --- | --- | --- |
| Acros 100 | Agfa Vista 200 | Astia 100F |
| Early iPhone | Ektachrome 100VS | Ektar 100 |
| HP5 Plus 400 | Kodachrome 64 | Portra 160 |
| Portra 400 | Portra 800 | Pro 400H |
| Provia 100F | Reala 100 | Superia 400 |
| Tri-X 400 | Velvia 50 | |

## 曝光与 RAW 参数

- 连续自动与区域自动使用设备 AE，区域模式排除普通测光的高光反馈。全手动由 ISO 和快门决定，优先模式用测光偏差驱动未固定的变量。锁定使用设备的 `.locked`。
- 现场 RAW 保存用户 EV 供记录，渲染增益只纳入 DNG `BaselineExposure` 和用户选择的风格。带旧曝光规则的记录和离线测试仍可重现。滤镜的曝光与密度选择按像素渲染链执行，与测光状态分离。
- 解码器统一关闭额外锐化、细节增强、局部色调映射、局部对比度和 Boost，设为 SDR。色彩与亮度降噪仍按原项目设置。系统镜头校正只运行一次，白平衡用拍摄元数据起步。基线在解码时归零并在渲染中恢复。暗部 Boost 保持原有解码器默认行为，待不同 iOS 版本用同一 DNG 对照。保留有条件的第二份低曝光解码，用于检查 CIRAWFilter 阶段的高光截断。
- 经过 ISP 的 SDR 预览无法还原全部 RAW 细节。取景校准只在统计配对可靠时学习。无随帧 ISO 和曝光时间时照常取景和拍摄。

手动或锁定曝光下，ProRAW 请求使用 `.speed` 保留设置的曝光。如果系统只交付 12 MP，会显示提示。 [Apple 自定义曝光](https://developer.apple.com/documentation/avfoundation/avcapturedevice/setexposuremodecustom(duration:iso:completionhandler:))

| CIRAWFilter 参数 | 归属 |
| --- | --- |
| `decoderVersion`、`isDraftModeEnabled`、`scaleFactor` | 先选支持的版本，再应用配置。草稿仅用于分析，全尺寸输出按可用尺寸冲洗。 |
| `sharpnessAmount`、`detailAmount`、`contrastAmount`、`localToneMapAmount` | 支持时置零。 |
| `extendedDynamicRangeAmount`、`boostAmount`、`exposure`、`baselineExposure` | SDR、无系统 Boost。常规解码曝光归零，单独低曝光解码用于高光；原 DNG 基线在渲染端应用。 |
| `luminanceNoiseReductionAmount`、`colorNoiseReductionAmount` | 保留原用户设置。 |
| `neutralChromaticity`、`neutralLocation`、`neutralTemperature`、`neutralTint` | 从拍摄元数据取中性参考，根据可信度选择是否以色温／色调改写，前两者维持解码器输入。 |
| `isLensCorrectionEnabled`、`isGamutMappingEnabled`、`orientation` | 支持时启用解码端镜头校正，保持色域映射并沿用 DNG 方向。镜像和构图裁切在渲染端处理。 |
| `boostShadowAmount`、`shadowBias`、`moireReductionAmount`、`despeckleAmount`、`isHighlightRecoveryEnabled` | 当前沿用系统／解码器默认；具体默认值和 RAW 版本差异待样片实测。 |
| `linearSpaceFilter`、预览图、语义遮罩 | 使用独立共享渲染器，无额外挂接线性滤镜；预览走视频通道。 |

[Apple CIRAWFilter](https://developer.apple.com/documentation/coreimage/cirawfilter)

## 公开资料

- Halide 的 Process Zero 说明了单帧传感器数据、手动曝光与动态范围取舍。 [Halide Process Zero](https://www.lux.camera/introducing-process-zero-for-iphone/)
- Leica LUX 的公开说明把镜头、光圈观感和创作风格放在拍摄界面中。 [Leica LUX](https://leica-camera.com/en-US/photography/leica-apps/leica-lux)
- Lightroom Camera 的公开帮助用于核对 DNG 和曝光、白平衡控制入口。 [Adobe Lightroom Camera](https://helpx.adobe.com/lightroom-cc/using/capture-photos-mobile-ios.html)
- ProCamera 的公开功能包括 RAW、ProRAW 和快门、ISO、对焦、白平衡控制。 [ProCamera](https://www.procamera-app.com/en/)
- NOMO CAM 与 FIMO 的公开描述用于比较胶片操作习惯和预览体验。 [NOMO CAM](https://apps.apple.com/us/app/nomo-cam-point-and-shoot/id1362548649) · [FIMO](https://apps.apple.com/us/app/fimo-analog-camera/id1454219307)
- DNG 规范用于核对白平衡、色彩矩阵和基线曝光的职责。 [Adobe Digital Negative](https://helpx.adobe.com/camera-raw/digital-negative.html)

## 验证边界

本地合成测试只生成带已知输入的 DNG。macOS Runner 的 iOS 模拟器运行 Core Image、Metal 和编码器，还可对公开的真实 DNG 执行离线冲洗。原工作流的 iPhone 15 Pro Max 长焦文件用于检查高光及解码，不能校准 iPhone 15 Pro 的 3× 物理长焦。目录 raw.pixls.us 有 iPhone 6s Plus、7 Plus、初代 SE 的 DNG，当前目录未列出 iPhone 15 Pro。参照图与同场景对比规范见 [拍摄清单](shooting-list.md)。 [公开 RAW 目录](https://raw.pixls.us/)

三摄 ColorChecker、灰卡、平场、混合光、低照度长焦、高反差、连续拍摄和 Instruments 测量需要真机。取景间的亮度阶跃、随帧 EXIF 可用性、操作手感和侧载后的安装行为也需要在 iPhone 15 Pro 验证。主取景界面已重排，设置、相册和风格编辑保留原有入口。
