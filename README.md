# 零锐化相机（ZeroSharpCamera）

一个只给自己用的 iPhone 拍照 App：单帧 Bayer RAW、几乎零处理、不锐化、不做 HDR、有自然颗粒，
内置 16 款胶片模拟风格（G'MIC / RawTherapee 胶片模拟合集，64³ 精度），也可以导入自己的 .cube LUT。

- SwiftUI，最低 iOS 17，不用任何第三方库
- 用 XcodeGen（`project.yml`）生成工程，用 GitHub Actions 的 macOS 云端机器编译，**不需要 Mac**
- 编译产物是一个未签名的 `.ipa`，在 Windows 上用 Sideloadly + 免费 Apple ID 装到手机上

---

## 目录

1. [这个 App 做了什么（画质说明）](#一这个-app-做了什么画质说明)
2. [诚实说明：做不到或和需求不同的地方](#二诚实说明做不到或和需求不同的地方)
3. [文件清单](#三文件清单)
4. [安装教程（零基础）](#四安装教程零基础)
5. [内置的胶片风格](#五内置的胶片风格)
6. [怎么微调默认效果](#六怎么微调默认效果)
7. [编译报错怎么办](#七编译报错怎么办)

---

## 一、这个 App 做了什么（画质说明）

### 拍摄
- `AVCapturePhotoOutput` 拍**单帧 Bayer RAW**（用 `AVCapturePhotoOutput.isBayerRAWPixelFormat` 筛选，不是 ProRAW）。
- 可选：**设置 → 拍摄格式 → 主摄 4800 万像素（ProRAW）**。打开后主摄（1x / 2x）改拍 Apple ProRAW 4800 万，2x 裁切后仍是 1200 万；
  ProRAW 由系统生成，**已包含苹果的多帧合成和降噪，无法关闭**，App 冲洗时仍关闭局部色调映射、不锐化，其余处理不变。默认关闭。
  只请求 RAW、不请求处理后的照片，所以不会触发 Deep Fusion / Smart HDR 等多帧合成。
- 镜头：0.5x 超广角、1x 主摄、2x（主摄中心裁切）、3x 长焦（16 Pro 系列会自动显示为 5x）。
  启动时逐个检测，不支持 Bayer RAW 的镜头自动隐藏。
- **连续变焦**：在取景框上双指缩放，0.5x 到最长焦 ×3 之间任意倍率。超出镜头本身的部分用**中心裁切**
  （RAW 不支持系统的数码变焦；裁切不插值放大，所以倍率越高像素越少，顶栏会显示实际像素）。
  缩放过程中不换镜头、画面连续；松手后自动换到最合适的那颗镜头（和系统相机一样）。
- 换镜头：换输入、设格式、关系统算法放在**一次**会话配置里提交（苹果推荐的做法），
  切换期间保留最后一帧并加模糊过渡，不黑屏。
- 点击画面对焦 + 测光（苹果 AVCam 示例的做法：在该点对焦、测光一次后保持；画面主体明显变化时自动回到中心连续对焦）；
  曝光补偿点顶栏的 **EV** 按钮用滑块调，也可以在取景框上**上下滑动**。
- **高光优先测光**（App 自己的算法，默认开）：专业摄影师拍 RAW 的做法“宁暗勿曝”。每秒约 5 次检查取景画面里
  到顶的像素：面积超过 0.2% 就把曝光往下压 1/6～1/3 档（灯泡、反光这种小亮点不管），最亮处明显有余量时再慢慢加回；
  最多压 1 档（ISO ≥ 1600 / 3200 时最多 0.5 / 0.3 档，避免暗部噪点）；整体很暗（逆光人像）时不压，保主体。
  压暗和恢复之间有缓冲区、每次调整后等两次测量，曝光不会来回跳。冲洗时自动亮度把整体亮度补回来，高光细节就保住了。
  只改变拍摄曝光量，不做任何图像处理。正在压暗时顶栏 EV 变橙色。
- **过曝警告（斑马纹）**：设置里打开，相机视频里到顶的地方显示移动斜纹；只显示，不进照片。
- **音量键拍照**（iOS 17.2 起，苹果的 `AVCaptureEventInteraction`，和系统相机一样）。
- 按苹果官方示例处理各种意外：来电 / 其他 App 占用相机 / 分屏 / 过热时显示“相机已暂停”并自动恢复；
  会话出错（媒体服务重置）自动重启；手机发热时取景临时降到 20 / 15fps（拍照画质不受影响）；
  快门用 iOS 17 的 `AVCapturePhotoOutputReadinessCoordinator` 管理，不会连按堆积。
- **白平衡**（顶栏 **WB** 按钮）：
  | 选项 | 做了什么 |
  |---|---|
  | 自动（默认） | 系统自动白平衡 + App 自己的“去偏色”（见下方处理链第 3 步），强度可在面板里直接拉 |
  | 锁定 | 把当前白平衡锁住（相机增益和 App 的去偏色量一起锁），换镜头也保持 |
  | 日光 5500K / 阴天 6500K / 阴影 7500K / 白炽灯 3200K / 荧光灯 4000K | 固定色温，App 不再自动校正 |
  | 手动 | 色温 2500–8000K、色调 -40…+40 |

  锁定 / 预设 / 手动是把白平衡增益设到相机上（`setWhiteBalanceModeLocked`），所以取景框和 DNG 里记录的
  “拍摄时白平衡”是同一个值。白平衡增益不改变 RAW 像素本身，DNG 在 Lightroom 里照样可以随意改白平衡。
  每次打开 App 都从“自动”开始，免得忘了关预设。

### 成片处理链（全程 16 位半浮点 RGBAh，工作空间：线性 Display P3 extended）
1. `CIRAWFilter` 解码：锐化 = 0、细节 = 0、局部对比度 = 0、`localToneMapAmount = 0`、
   `extendedDynamicRangeAmount = 0`（强制 SDR）、`boostAmount = 0`（线性输出，不用系统曲线）；
   亮度降噪默认 0.03（极轻，保留颗粒和纹理），JPEG 质量默认 94（“标准”方案），色彩降噪默认 0.5（去彩色噪点）。
2. **自动亮度**：分析亮度直方图，只做一个全局曝光增益：让第 99.5 百分位落在约 90% 白，
   同时限制中间调最多比正常暗 1/3 EV、亮 1 EV（**不会为了高光把整张照片压暗**，高光交给曲线的柔和肩部）；高光已被传感器截断时以中间调为准；总范围 -3…+5 EV。
3. **自动白平衡去偏色**（App 自己的算法，只在白平衡“自动”时）：系统自动白平衡在室内暖光、阴天时会故意留色偏，
   照片容易偏黄。App 在缩小的草稿解码上迭代“找灰”（离中性越远权重越小，排除过曝和太暗的像素），估计剩余的光源色偏；
   灰色像素占比 2% 以下不校正、10% 以上完全可信、中间平滑过渡；色偏分成**色温（蓝↔黄）**和**色调（绿↔品红）**两个方向，
   色温最多校正约 ±0.6 档，色调只校正很少（最多 ±0.15 档，误判时最难看）；默认只去掉 70%，保留一点氛围。
   **成片怎么施加**：和 Lightroom / Adobe DNG 标准调白平衡一样，在 RAW 解码这一步改**色温 / 色调**（`CIRAWFilter.neutralTemperature / neutralTint`，
   走相机自己的色彩矩阵，颜色换算比后期乘增益准）。具体值是自动求解的：分别把色温、色调挪一点各解码一次草稿，
   量出“灰色像素”怎么变，解 2×2 方程得到需要的色温 / 色调（色温在 mired 刻度上算），限幅后再解码一次验证；
   验证不通过才退回“乘一组全局增益”。**不做任何局部处理**。
   取景框（视频流）没有 RAW，用同一个估计结果直接乘增益（时间上平滑，移动镜头时不忽闪）。
   拍摄时用到的色温 / 色调（或增益）会记下来，“重新冲洗”时沿用，颜色和原片一致。
4. 色温、曝光、cos⁴ 光学暗角（在场景线性空间）。
5. 光晕：在 log 亮度上用 smoothstep 做平滑阈值，只取真正的高光；三级高斯模糊加权叠加，红橙色；
   只做加法，不会在普通边缘产生白边或黑边。
6. **全局色调曲线**：对数空间的 log-logistic S 曲线 `y = G·Yᶜ/(Yᶜ+S)`，处处光滑、没有折点；
   中灰 0.18 → 0.18，传感器白点 → 白；0.9 以上用 tanh 软肩柔和滚降。
   曲线只作用于亮度，颜色按比例保持（色相不偏），高光渐进走向白色。
7. 饱和度：越饱和的颜色加得越少；之后做**平滑色域映射**（沿色度方向软压缩），不会溢色、色块或荧光感。
8. 胶片 LUT：先平滑映射进 sRGB 色域 → 转 sRGB 编码 → `CIColorCube`（32 位浮点数据，原文件尺寸，三线性插值）
   → 转回线性。风格强度、肤色保护、中性灰保护直接“烘焙”进 LUT 格点，依然平滑。
   （胶片风格默认用“原生算法”，不走第 6–8 步，见第五节“原生算法”。）
9. 颗粒：三个尺度的程序化噪声（每层旋转、偏移不同，哈希周期 2³²，不会出现重复图案），
   只有亮度、没有彩色噪点，中间调最明显、深暗部和高光弱；颗粒尺寸随输出分辨率缩放。
10. 输出色域平滑映射 → 在输出编码空间加 ±1 LSB 三角分布抖动 → 最后一步才量化为 8 位。
11. 只保存普通 SDR 的 JPEG（可选 HEIC），**不写 HDR 增益图**，不复制带 HDR 标记的 Apple MakerNote，不写 GPS。
    可选同时保存 DNG 原片（作为同一张照片的附加资源）。

    **存储方案**（设置 → 存储，一键切换；手动改了格式 / 质量 / DNG 会显示“自定义”）：

    | 方案 | 保存内容 | 1200 万像素每张约 | 说明 |
    |---|---|---|---|
    | 省空间 | HEIC，质量 90 | 2–4 MB | 比 JPEG 小一半左右，画质肉眼看不出差别；Windows 要装“HEIF 图像扩展”才能打开 |
    | 标准（默认） | JPEG，质量 94 | 4–7 MB | 哪里都能打开 |
    | 完整 | JPEG 质量 96 + DNG | 约 30 MB（ProRAW 4800 万约 80 MB） | 能“重新冲洗”、能用 Lightroom 后期 |

    大头是 DNG（1200 万像素 Bayer RAW 约 24 MB）。不做后期就不需要它。设置里会显示最近平均每张的实际大小。
    已经拍的照片：DNG 和照片存在一起，PhotoKit 不能只删掉其中的 DNG；系统相册「相簿 → 媒体类型 → RAW」能找到所有带 DNG 的照片。

**全程没有任何锐化、清晰度、结构增强。** 取景框的缩放也只用双线性插值。

### 取景框
- 不用 `AVCaptureVideoPreviewLayer`，用 `AVCaptureVideoDataOutput` + Core Image + `MTKView` 自己画，
  `CAMetalLayer.wantsExtendedDynamicRangeContent = false`，色彩空间 sRGB。
- 关闭：自动视频 HDR、视频 HDR、防抖；色彩空间设为 sRGB；优先选择支持 Bayer RAW、8 位（非 10 位 HDR）的格式。
- 每一帧都走**和成片同一条处理链**（曝光、曲线、高光滚降、LUT、光晕、暗角、颗粒）。
- **自动校准**：每拍一张，比较拍照那一刻的取景帧和成片的直方图、平均色彩，更新一条平滑的校正曲线（每颗镜头分开）。
- **自动亮度按“场景”平滑**：取景框的自动亮度记的是“场景亮度”（画面需要的增益 + log2(这一帧的 ISO × 快门)，
  ISO 和快门取自每一帧自带的 Exif，和画面严格对应）。相机自己调曝光时，下一帧立刻反向补偿，
  取景框不会先闪一下再慢慢回来；分析按时间（约 6 次/秒）而不是按帧数，暗处帧率低时也不会变慢。
- **点按 = 对焦 + 测光**：对焦一次后保持；测光是“以点按位置为准的连续测光”（和系统相机一样，不把曝光锁死，
  否则移动手机对着更亮的地方会一直过亮）。这时 App 的自动亮度和高光保护都让开，
  取景框和成片的亮度都由这一点决定（那一点亮度正常）；画面明显变化后自动回到整体测光。重新冲洗时保持一致。
- **界面**：取景框下方实时显示 ISO / 快门 / 光圈（点测光、高光保护时有标记）；水平仪（接近水平时出现，对齐变黄并轻震，
  设置里可关）；手机横过来时图标、镜头倍率、缩略图跟着转正；镜头选择是毛玻璃底，亮画面上也看得清；
  点测光期间对焦框留在原处；有照片在冲洗时快门外圈显示进度。
- **暗处最低 15fps**：快门最慢 1/15 秒。系统默认在很暗时会把帧率降得更低，取景卡顿，对焦、测光也更慢；
  手持慢于 1/15 秒本来也容易糊。
- **暗处曝光修正**：很暗时系统会给取景视频额外提亮（RAW 没有），实测暗室里取景框比成片亮约 3 档。
  这是“曝光”差，校准曲线修不了，所以另按光线档位（log2(ISO × 快门) + 相机不够亮的程度）记录：
  取景帧和成片中间调差 ≥ 0.35 档时记进那一档（不进校准曲线），之后同样暗的环境里取景框直接按这个量减曝光。
  正常光线下两者一致，什么都不记。这个修正只会让取景框变暗、不会变亮；点按测光的照片不参与。
- **暗部去色**：视频接近全黑时（8 位亮度只有几档），色度只剩噪声和量化偏差，换成 RGB 会出现负值、整片发绿，
  再被自动亮度放大就是满屏绿斑。反推场景数据时按亮度平滑淡出这些地方的颜色（亮度不变）。
- 实时直方图按处理后的取景画面计算。
- **省电 / 防发热**（画面和成片效果不变）：
  - 取景画面只在显示时由 GPU 渲染一次；自动亮度、白平衡、校准统计、直方图、风格缩略图共用一张
    约 5 次/秒的 240 像素分析小图，不再为了统计把整条处理链在全分辨率上额外渲染；
  - 显示层按需绘制：相机来一帧才画一帧（原来每秒空转 60 次）；
  - 取景流用相机原生的 YUV 4:2:0（比 BGRA 少一次转换、带宽减半）；
  - 风格缩略图只在风格抽屉打开时更新（约 1 次/秒）；直方图关掉就不计算；
  - 打开设置页时暂停取景处理；看照片时相机整个停掉，回来再启动；
  - 手机发热时取景临时降帧（见上方“拍摄”）。

---

## 二、诚实说明：做不到或和需求不同的地方

| 项目 | 说明 |
|---|---|
| `isGlobalToneMappingEnabled` | 需求写的是“设为 false”，**代码里设为 true**。Apple 文档：默认的 false 表示“不同像素可以用不同的色调曲线”（也就是局部色调映射），true 才是“整幅画面一条全局曲线”。为了去掉局部色调映射，必须设为 true。它只影响取景视频流，不影响 RAW 成片。 |
| 取景框一致性 | 系统视频流仍有少量**无法关闭**的降噪等 ISP 处理，而且视频流已经被系统的色调曲线渲染过，App 只能用参考曲线近似反推回场景数据。所以取景框只能**高度接近**成片，不能保证 100% 一致；自动校准会随拍摄逐步缩小差距。 |
| 2x 分辨率 | Bayer RAW 不包含数码变焦，2x 是在 RAW 上中心裁切，成片约 300 万像素（2016×1512）。没有做插值放大（放大会引入类似锐化的感觉）。 |
| 1200 万像素 | 第三方 App 的 Bayer RAW 最高 1200 万像素（48MP 传感器会合并像素），这是系统限制（开发者实测把尺寸设成 4000 万也只能拿到 1200 万）。想要 4800 万只能用 ProRAW（设置里可选），代价是带上苹果无法关闭的多帧合成和降噪。 |
| LUT 尺寸 | `CIColorCube` 可靠支持的最大尺寸按 64 处理。超过 64 的 LUT 会三线性降采样到 64；小于 33 的 LUT（例如 G'MIC 网站的 13³ .cube）会用单调三次插值平滑升采样到 33³（经过原始每个格点，不增加细节，只消除三线性插值的折线）。两种情况都会在界面上明确提示。33–64 按原精度使用。 |
| `boostShadowAmount` | 保持系统默认，没有设为 0：不同系统版本对它“中性值”的定义不明确，贸然设 0 可能压黑暗部。`boostAmount = 0` 已经让输出是线性的。 |
| 未经真机编译验证 | 我没有 Mac，也没法在这里跑 Xcode。代码只用了确定存在的公开 API，并都做了支持性检查，但仍可能有个别编译错误；把报错发给我，我会给出修改后的完整文件。 |
| 内置 LUT 精度 | 内置风格来自 G'MIC 网站的 HaldCLUT（.png），是 **8 位、64³**：每个格点的数值精度是 1/255。已无损转成 .cube（数值 = 字节 ÷ 255），没有平滑或改动。G'MIC 网站同时提供的 .cube 只有 13³，实测与 64³ 版平均相差约 3.5/255，所以没有用它。 |
| 没有 Gold 200 | G'MIC 的胶片包里没有 Kodak Gold 200，**没有拿别的胶片冒充**。暖调消费级负片可以用内置的 Agfa Vista 200。 |
| 胶片模拟只是近似 | G'MIC 官方声明这些 LUT 只是“近似”对应胶片的风格，网上也没有找到与真实胶片逐款对比的严谨评测。 |

---

## 三、文件清单

```
project.yml                                   XcodeGen 工程描述（Bundle ID 在这里改）
.github/workflows/build.yml                   GitHub Actions：生成工程、不签名编译、打包 .ipa
LUTs/                                         放 .cube 胶片 LUT 的文件夹（会整体打包进 App）
Support/                                      编译时 XcodeGen 自动生成 Info.plist 到这里
Sources/ZeroSharpCamera/
  App/ZeroSharpCameraApp.swift                App 入口
  App/AppSettings.swift                       设置（自动保存）
  Camera/CameraController.swift               相机会话、格式选择、关闭 HDR、RAW 拍摄、对焦
  Camera/PhotoCaptureDelegate.swift           单次拍摄回调
  Camera/PreviewProcessor.swift               取景框逐帧处理、风格小预览渲染
  Camera/LensOption.swift                     镜头定义
  Camera/WhiteBalance.swift                   白平衡预设、相机白平衡增益换算
  Processing/ZeroKernels.metal                Core Image Metal 内核（曲线、色域映射、颗粒、光晕、抖动……）
  Processing/KernelLibrary.swift              加载内核
  Processing/ImagePipeline.swift              成片与取景框共用的处理链
  Processing/ToneCurve.swift                  log 空间色调曲线
  Processing/AutoExposure.swift               自动亮度（全局曝光）
  Processing/AutoWhiteBalance.swift           自动白平衡去偏色（找灰、可信度、色温/色调分开）
  Processing/HighlightGuard.swift             高光优先测光（拍摄时防过曝）
  Processing/RAWDeveloper.swift               RAW 冲洗
  Processing/PhotoEncoder.swift               JPEG/HEIC 编码（无 HDR 增益图、无 GPS）
  Processing/ImageStats.swift                 直方图与读回
  Processing/PreviewCalibration.swift         取景框自动校准
  Processing/ColorMath.swift                  色彩空间与工具函数
  Styles/CubeLUT.swift                        .cube 解析（中文报错）
  Styles/FilmStyle.swift                      风格模型
  Styles/FilmStyleDefaults.swift              ★ 所有风格默认值（颗粒/光晕/暗角/强度）
  Styles/LUTBaker.swift                       强度、肤色保护、中性灰保护烘焙；原生算法 LUT 烘焙
  Styles/StyleLibrary.swift                   读取内置 LUT、导入/重命名/删除
  Library/PhotoLibraryService.swift           存相册（JPEG + DNG）、读取 DNG
  UI/*.swift                                  界面（取景、白平衡/曝光面板、风格抽屉、调节面板、设置、致谢、查看器）
  Resources/Assets.xcassets                   App 图标
```

---

## 四、安装教程（零基础）

> 整个过程：GitHub 上编译出 `.ipa` → 下载到 Windows 电脑 → 用 Sideloadly 装到 iPhone。
> 第一次大约需要 1 小时，之后每次更新 10 分钟左右。

### 第 1 步：注册 GitHub

1. 打开 <https://github.com>，点右上角 **Sign up**。
2. 输入邮箱、设置密码、用户名，按提示完成邮箱验证。

### 第 2 步：准备仓库

**如果你是从我（Claude）这里拿到的代码**：代码已经推送到你的仓库 `2gwonu/my-project` 的分支
`claude/zero-sharpening-camera-app-bnjcmy` 上了，可以直接跳到第 3 步。
在仓库页面左上角有一个分支下拉框（默认显示 `main`），切换到这个分支就能看到所有文件。
（也可以在仓库页面点 **Pull requests → New pull request** 把它合并到 `main`，之后都在 `main` 上操作。）

**如果要从零新建仓库**：

1. 登录后点右上角 **+** → **New repository**。
2. Repository name 填 `ZeroSharpCamera`，选 **Private**（私有）或 Public（公开）。
   - 公开仓库：GitHub Actions 免费不限时。
   - 私有仓库：免费账户每月 2000 分钟，但 macOS 机器按 10 倍计算，相当于每月约 200 分钟（大约能编译 20 次），一般够用。
3. 勾选 **Add a README file**，点 **Create repository**。
4. 上传文件：在仓库页面点 **Add file → Upload files**，把电脑上的 `Sources` 文件夹、`LUTs` 文件夹、
   `project.yml`、`README.md` **直接拖进网页**（用 Chrome 或 Edge 拖整个文件夹会保留目录结构），
   页面底部点 **Commit changes**。
5. `.github` 这种以点开头的文件夹，网页拖拽有时会被忽略，所以 workflow 文件单独建：
   点 **Add file → Create new file**，文件名一栏输入 `.github/workflows/build.yml`
   （输入 `/` 时会自动变成文件夹），把 `build.yml` 的内容整段复制粘贴进去，点 **Commit changes**。

### 第 3 步：胶片 LUT（已经内置，可以跳过）

仓库的 `LUTs/` 文件夹里已经放好了 16 款胶片风格（见[第五节](#五内置的胶片风格)），直接编译即可。

想再加别的胶片：
1. 打开 <https://gmic.eu/color_presets/>，在 **Select category** 里选 `Films: ...` 开头的分类
   （作者 Pat David），拉到页面最下面点 **[Download .png HaldCLUT]** 下载整包（**不要选 .cube，那个只有 13³**）。
2. App 内置只认 .cube，.png 需要先转换：把 .png 发给 Claude 帮你转，或者直接在 App 里导入别处下载的 .cube。
3. 转好的 .cube 上传到 GitHub 仓库（注意切换到正确的分支）的 `LUTs` 文件夹：**Add file → Upload files** → **Commit changes**。
   - 文件名就是 App 里显示的风格名，同时用来匹配默认参数（保留胶片名称关键词，比如 `Portra 400`）。
   - LUTs 文件夹是空的也能正常编译运行，App 里只会显示“原片”风格。
   - 单个文件超过 25MB 网页传不上去（64³ 的 .cube 约 7MB，没问题）。

### 第 4 步：运行 GitHub Actions，下载 .ipa

1. 每次提交（Commit）文件后，编译会**自动开始**。也可以手动：点仓库顶部的 **Actions** 标签 →
   左边选 **Build IPA** → 右边点 **Run workflow** → 选分支 → 绿色 **Run workflow**。
   - 第一次打开 Actions 页面如果提示要启用，点 **I understand my workflows, go ahead and enable them**。
2. 等 5–15 分钟，出现绿色 ✅ 表示成功；红色 ❌ 表示失败（看[第七节](#七编译报错怎么办)）。
3. 点进这次运行，页面最下面 **Artifacts** 里有 **ZeroSharpCamera-ipa**，点击下载。
4. 下载到的是一个 zip，右键 → 全部解压缩，得到 `ZeroSharpCamera.ipa`。

### 第 5 步：改 Bundle ID（第一次安装前做一次）

免费 Apple ID 安装时，Bundle ID 必须是全世界唯一的。打开仓库里的 `project.yml`，点右上角铅笔 ✏️ 编辑，
找到这一行：

```yaml
        PRODUCT_BUNDLE_IDENTIFIER: com.example.zerosharpcam
```

把 `com.example.zerosharpcam` 改成你自己的，比如 `com.zhangsan.zerosharpcam`（只用英文小写字母、数字、点），
点 **Commit changes**，等 Actions 重新编译后再下载 .ipa。

（Sideloadly 的高级选项里也能临时改 Bundle ID，但改在 `project.yml` 里最省事。）

### 第 6 步：在 Windows 上用 Sideloadly 安装

1. **安装 iTunes 和 iCloud（必须是苹果官网版本，不要用微软商店版）**：
   - iTunes：<https://www.apple.com/itunes/>，往下找 “Windows 版本下载” 或 “Looking for other versions”，下载 64 位安装包。
   - iCloud：<https://support.apple.com/zh-cn/HT204283> 找到官网直接下载的版本。
   - 如果已经装了微软商店版，先在“设置 → 应用”里卸载再装官网版。
2. 下载 Sideloadly：<https://sideloadly.io>，安装并打开。
3. 用数据线把 iPhone 连上电脑，iPhone 上弹出“要信任此电脑吗？”点 **信任**，输入锁屏密码。
4. Sideloadly 窗口里：
   - **iDevice** 一栏应显示你的 iPhone；
   - **Apple account** 填你的 Apple ID 邮箱（建议用一个专门的小号 Apple ID）；
   - 把 `ZeroSharpCamera.ipa` 拖到左边的 IPA 图标上；
   - 点 **Start**，按提示输入 Apple ID 密码；如果开了双重认证，手机上会收到 6 位验证码，填进去。
5. 底部显示 **Done.** 就装好了。

### 第 7 步：在 iPhone 上打开「开发者模式」并信任描述文件

1. **开发者模式**（iOS 16 起需要）：打开 **设置 → 隐私与安全性**，拉到最底部找到 **开发者模式**，打开它，
   手机会要求重启；重启后解锁，弹窗里点 **打开**，再输入锁屏密码。
   - 如果找不到“开发者模式”，先用 Sideloadly 装一次 App，这个选项就会出现。
2. **信任描述文件**：打开 **设置 → 通用 → VPN 与设备管理**，在“开发者 App”下点你的 Apple ID，
   点 **信任“xxx”**，再点 **信任**。
3. 回到桌面打开“零锐化相机”，允许相机权限和照片权限（选“允许完全访问”，这样才能在 App 里查看照片和重新冲洗 DNG）。

### 第 8 步：每 7 天重新签名

免费 Apple ID 签出来的 App **7 天后会打不开**（点开会闪退或提示无法验证）。照片不会丢（都存在系统相册里）。

**方法 A（最简单）**：每周把 iPhone 连上电脑，打开 Sideloadly，用同一个 Apple ID 把**同一个 .ipa** 再装一遍
（点 Start）。Bundle ID 不变的话，App 里的设置和导入的 LUT 都会保留。

**方法 B（自动续签）**：Sideloadly 有自动刷新功能。安装时在 Sideloadly 里勾选 **Advanced options → Automatically refresh**
（不同版本叫法可能略有不同），并保持 Sideloadly 在电脑后台运行；手机和电脑在同一个 Wi-Fi 下时，它会在到期前自动重签。
第一次需要用数据线连接，并在 iTunes 里勾选“通过 Wi-Fi 与此 iPhone 同步”。

其他限制：免费 Apple ID 同一时间最多装 3 个自签名 App；每 7 天最多创建 10 个 App ID（经常改 Bundle ID 会用完）。

---

## 五、内置的胶片风格

App 里点取景框下方的风格名（或右下角的滤镜按钮）打开风格抽屉；每款显示通俗中文名，下面一行小字是胶片型号。
中文名在 `Styles/FilmStyleDefaults.swift` 的 `nickname` 里改。

全部来自 G'MIC 网站的胶片模拟 HaldCLUT（作者 Pat David 等，与 RawTherapee Film Simulation Collection 同源），
8 位 64³，无损转换为 `LUTs/` 里的 .cube。文件名 = 胶片型号（小字）。

| 类别 | App 里的名字（胶片型号） | 原始文件（G'MIC 分类 / 文件名） | 默认参数（颗粒 / 光晕 / 暗角 / 强度） |
|---|---|---|---|
| 数码直出 | **老 iPhone 质感**（Early iPhone） | 本 App 自己写的 33³ LUT | 0 / 0 / 0.06 / 100% |
| 彩色负片 | **柔和人像**（Portra 160） | Negative [New] / `kodak_portra_160` | 0.22 / 0.30 / 0.10 / 85% |
| 彩色负片 | **温暖人像**（Portra 400） | Negative [New] / `kodak_portra_400` | 0.32 / 0.35 / 0.12 / 85% |
| 彩色负片 | **暖调颗粒**（Portra 800） | Negative [New] / `kodak_portra_800` | 0.45 / 0.40 / 0.14 / 85% |
| 彩色负片 | **鲜艳风景**（Ektar 100） | Negative [Color] / `kodak_ektar_100` | 0.12 / 0.28 / 0.10 / 85% |
| 彩色负片 | **清新日系**（Pro 400H） | Negative [New] / `fuji_400h` | 0.30 / 0.32 / 0.10 / 85% |
| 彩色负片 | **富士日常**（Superia 400） | Negative [Old] / `fuji_superia_400` | 0.40 / 0.35 / 0.12 / 85% |
| 彩色负片 | **真实自然**（Reala 100） | Negative [Color] / `fuji_superia_reala_100` | 0.15 / 0.28 / 0.10 / 85% |
| 彩色负片 | **暖黄怀旧**（Agfa Vista 200） | Negative [Color] / `agfa_vista_200` | 0.30 / 0.35 / 0.14 / 85% |
| 彩色反转片 | **浓郁风光**（Velvia 50） | Slide [Color] / `fuji_velvia_50` | 0.12 / 0.12 / 0.15 / 80% |
| 彩色反转片 | **通透标准**（Provia 100F） | Slide [Color] / `fuji_provia_100f` | 0.15 / 0.12 / 0.12 / 85% |
| 彩色反转片 | **柔美肤色**（Astia 100F） | Slide [Color] / `fuji_astia_100f` | 0.15 / 0.12 / 0.12 / 85% |
| 彩色反转片 | **复古经典**（Kodachrome 64） | Slide [Color] / `kodak_kodachrome_64` | 0.20 / 0.15 / 0.15 / 85% |
| 彩色反转片 | **高饱和**（Ektachrome 100VS） | Slide [Color] / `kodak_ektachrome_100_vs` | 0.15 / 0.12 / 0.12 / 85% |
| 黑白 | **硬朗黑白**（Tri-X 400） | Black and White / `kodak_tri-x_400` | 0.60 / 0.12 / 0.15 / 100% |
| 黑白 | **经典黑白**（HP5 Plus 400） | Black and White / `ilford_hp_5_plus_400` | 0.55 / 0.12 / 0.15 / 100% |
| 黑白 | **细腻黑白**（Acros 100） | Black and White / `fuji_neopan_acros_100` | 0.35 / 0.10 / 0.12 / 100% |

**老 iPhone 质感**：模仿早期 iPhone（单帧、没有 Smart HDR / Deep Fusion）那种直出观感——略暖、中间调有咬劲、暗部更沉、
绿色偏黄绿、天空偏青，没有颗粒和光晕。这是按经验写出来的近似风格，**不是从 iPhone 6 真机实测得来的**；
如果你有老 iPhone 拍的照片，可以发给 Claude 对照着调。

怎么选：日常人像街拍先试 **Portra 400**；风景蓝天 **Ektar 100**，更浓烈用 **Velvia 50**；
柔和人像 **Astia 100F**；清新淡雅 **Pro 400H**；暖调怀旧 **Agfa Vista 200**；黑白 **Tri-X 400**（反差强）或 **Acros 100**（细腻）。

没有收录的：
- **Kodak Gold 200**：G'MIC 胶片包里没有。
- **Print Films（Juan Melara 的 2383 等电影拷贝片）**：这类 LUT 一般是给 Log/Cineon 素材设计的，套在本 App 的 sRGB 图像上颜色会不对。
- 拍立得（Instant）系列、`+`/`++`/`-` 变体：数量太多，需要的话可以自己从 .png 转换后加进 `LUTs/`。

- 分类规则：文件名命中 `FilmStyleDefaults.swift` 里的关键词就用对应分类和默认值；没命中时，按 `velvia/provia/astia/kodachrome/ektachrome/chrome` 等词
  归为反转片，按 `ilford/delta/tmax/neopan/acros/hp5/tri-x` 等词归为黑白，其余归为负片。
  另外 App 会分析 LUT 数据本身，**输出完全没有色彩的自动归为黑白**（黑白风格不启用肤色/中性灰保护，避免给黑白图重新上色）。
- 这些 LUT 是为普通 sRGB 显示参考照片设计的，App 会在基础处理完成之后、在 sRGB 空间中套用，不会直接套在线性数据或 RAW 上。

### 原生算法（默认）

所有胶片风格（负片、反转片、黑白）默认用“原生算法”；**设置 → 风格 → 胶片原生算法** 关掉就回到经典算法。
“老 iPhone 质感”（模仿数码直出）和导入的 LUT 始终用经典算法。

为什么默认用它：专业胶片模拟工具都要求在场景数据（RAW / Log）上做胶片模拟，而不是套在已经渲染好的照片上——
例如 Filmbox 的说明书写明只有在 Log / 场景数据上才准确，darktable 的 spektrafilm、filmic 也把胶片 / 影调放在场景数据阶段。

两种算法的区别在高光：
- 经典：RAW 先被本 App 的数码曲线压成一张普通照片，再套 LUT。传感器在高光里还有的层次，在套 LUT 之前就被压掉了；
  某个通道到顶以后另外两个还在涨，天空会发青、亮肤色会发黄。
- 原生：RAW 的场景线性数据按“相对中灰的档数”对数编码（−10 … +6.5 档），
  一张专门烘焙的 48³ LUT 一次完成胶片影调和胶片颜色：
  - 中灰 +0.5 档以下与经典算法**完全一致**（同一条数码曲线 + 原 LUT 的灰阶），人脸、中间调的亮度和颜色不变；
  - 往上换成胶片的肩部（C1 连续，没有折点），按每款胶片的宽容度滚降到白：
    Portra / Pro 400H 4.5 档，Portra 800 / Reala 4 档，Ektar / Superia / Vista 3.5 档；
    Velvia / Ektachrome / Kodachrome 2 档，Provia / Astia 2.5 档；Tri-X 3.5、HP5 4、Acros 3 档。
    这些数值是按“负片宽容度大、反转片小”的公认特性估的，**不是实测胶片得来的**；
  - 颜色取自原 LUT（去掉它自带的明暗变化，只留色彩），色调和经典算法是同一套；
  - 传感器某个通道快到顶时（最后 1 档），颜色平滑地往中性靠，到顶处平滑淡成干净的白，不会出现假色。
- 风格强度为 0 时等于原片观感；肤色保护、中性灰保护、对比度、饱和度、颗粒、光晕都照常可调。
- 逆光、蓝天、窗边人像最能看出差别；普通光线下两者几乎一样。

### RAW 解码器版本

**设置 → RAW 解码** 显示最近一次冲洗实际用到的苹果 RAW 解码器版本，以及系统提供的全部版本。
App 不指定版本，用系统默认的。苹果的 **RAW 9**（iOS 27 起，用神经网络同时做去马赛克和降噪）系统默认不启用；
如果手机的系统提供了它，设置里会出现“使用 RAW 9 解码（实验）”开关，默认关闭——
它的降噪是内置的，画面更干净但传感器的自然颗粒会少一些，“色彩降噪”对它无效。

### 导入自己的 LUT

App 里：**设置 → 管理导入的 LUT → 从「文件」导入 .cube LUT**。
- 支持 17 / 33 / 64 等尺寸的 3D LUT，解析失败会给出中文提示，不会闪退。
- **请选为 Rec.709 / sRGB 输入设计的 LUT。给 Log 素材（S-Log、Apple Log、V-Log 等）用的 LUT 套在这里会颜色错误。**
- 导入后出现在风格列表最后的“导入”分组里，可重命名、左滑删除、调强度，也能叠加颗粒、光晕、暗角。

---

## 六、怎么微调默认效果

所有风格的默认值（强度、颗粒、颗粒大小、光晕、暗角、肤色保护、中性灰保护）集中在一个文件里：

```
Sources/ZeroSharpCamera/Styles/FilmStyleDefaults.swift
```

在 GitHub 网页上点开这个文件 → 铅笔 ✏️ 编辑 → 改数字 → Commit，Actions 会自动重新编译。
注意：你在 App 里手动调过的风格会记住你的调节值；想让新默认值生效，在 App 的调节面板里点 **重置**。

App 内的使用方法：
- 点风格列表里的风格切换；**再点一次已选中的风格**（或右下角滑块按钮）展开调节面板。
- 调节面板可调：风格强度、颗粒、颗粒大小、光晕、暗角、曝光、对比度、饱和度、色温、肤色保护、中性灰保护。每个风格的设置会分别记住。
- 左下角缩略图：查看刚拍的照片；保存了 DNG 的照片右上角有 **重新冲洗**，可换风格导出一张新照片，不影响原图。

---

## 七、编译报错怎么办

1. 在 Actions 里点进失败（红色 ❌）的那次运行，点左侧的 **build**。
2. 展开 **编译失败时列出错误** 这一步，把里面的内容全部复制发给我
   （也可以在页面底部 Artifacts 里下载 **build-log**，把整个日志文件发给我）。
3. 我会定位原因，并给出修改后的**完整文件**，你在 GitHub 网页上打开对应文件 → 铅笔编辑 → 全选替换 → Commit 即可。

常见情况：
- `cannot execute tool 'metal' due to missing Metal Toolchain`：workflow 里已经有自动下载 Metal 工具链的步骤，重新运行一次（Re-run jobs）。
- App 打开后顶部出现红色提示“Metal 着色器加载失败”：说明内核没有正确编译进 App，画质处理已降级为简化模式，把提示截图发给我。
