# 蜘蛛纸牌（原创离线版）

用 Flutter 编写的 iPhone / iPad 蜘蛛纸牌。玩法、规则和基础计分与经典蜘蛛纸牌一致，
牌面、牌背、图标、背景、音效全部由本仓库的代码原创绘制/合成，不含任何第三方图片或商标。

- 界面：简体中文
- 完全离线：不联网、无广告、无内购，不申请任何权限
- 依赖：`shared_preferences`（存档、设置、统计）、`audioplayers`（音效）、`material_ui`（Flutter 官方 Material 组件包）

---

## 一、从上传 GitHub 到安装到手机（Windows 电脑即可）

### 1. 把代码放到 GitHub

1. 注册并登录 <https://github.com>。
2. 右上角 **+ → New repository**，起个名字（例如 `spider-solitaire`），选 **Public** 或 **Private**，点 **Create repository**。
   - Public（公开）仓库的 Actions 编译时间免费不限量；
   - Private（私有）仓库每月免费 2000 分钟，但 **macOS 机器按 10 倍计时**，每次编译约消耗 100~150 分钟额度。
3. 上传代码，二选一：
   - **网页上传**：在新仓库页面点 **uploading an existing file**，把本项目文件夹里的所有文件和文件夹（包括 `.github` 文件夹）拖进去，点 **Commit changes**。
     注意：Windows 资源管理器默认隐藏以点开头的文件夹，`.github` 一定要传上去，否则不会自动编译。
   - **用 Git**（推荐，安装 <https://git-scm.com>）：
     ```bash
     cd 项目文件夹
     git init
     git add .
     git commit -m "蜘蛛纸牌"
     git branch -M main
     git remote add origin https://github.com/你的用户名/spider-solitaire.git
     git push -u origin main
     ```

### 2. 等待 GitHub Actions 编译

1. 打开仓库页面上方的 **Actions** 标签。第一次可能需要点 **I understand my workflows, go ahead and enable them**。
2. 每次推送代码都会自动运行 **iOS 编译**；也可以在左侧选 **iOS 编译 → Run workflow** 手动运行。
3. 一次运行包含两个任务：
   - **局号池 + 测试**（Linux，约 3~5 分钟）：检查/生成局号池，运行全部测试。
     测试失败**不会**阻止生成 ipa，失败项会显示在运行页面的 Summary 里。
   - **编译 iOS（不签名）**（macOS，约 10~15 分钟）。
4. 两个任务都变成绿色 ✅ 后，打开这次运行，页面最下方 **Artifacts** 里有 **spider_solitaire-ipa**，点击下载得到一个 zip，解压出 `spider_solitaire.ipa`。

### 3. 用 Sideloadly 安装到 iPhone

1. 在 Windows 上安装：
   - **iTunes**（务必从 Apple 官网下载的「非 Microsoft Store 版本」）和 **iCloud**（同样用官网版），Sideloadly 需要它们的驱动；
   - **Sideloadly**：<https://sideloadly.io>。
2. 用数据线连接 iPhone，手机上点 **信任此电脑**。
3. 打开 Sideloadly：
   - 左上角 **iDevice** 选你的手机；
   - **Apple ID** 填你的 Apple ID（免费账号即可，建议用一个专门的小号）；
   - 把 `spider_solitaire.ipa` 拖进 Sideloadly 窗口（或点左侧 IPA 图标选择）；
   - 点 **Start**，按提示输入 Apple ID 密码（开启了双重认证的会要求输入验证码）。
4. 安装完成后，在 iPhone 上打开 **设置 → 通用 → VPN 与设备管理**，点你的 Apple ID，选择 **信任**。
5. iOS 16 及以上第一次安装侧载应用，需要打开 **设置 → 隐私与安全性 → 开发者模式**，打开后重启手机并确认。
6. 桌面上出现 **蜘蛛纸牌** 图标，点开即可游戏。

> 免费 Apple ID 签名的 App **7 天后过期**，到期后用 Sideloadly 重新安装一次即可（存档会保留）。
> 免费账号同时最多安装 3 个侧载 App。

---

## 二、编译失败时，把哪部分日志发给我

在 Actions 里打开失败的那次运行，点红色 ❌ 的任务，再点红色 ❌ 的步骤展开日志：

| 失败的步骤 | 请发给我 |
| --- | --- |
| **安装依赖** | 整个步骤的日志 |
| **生成局号池** | 最后 50 行 |
| **运行测试** | 不影响出包。想修复的话，发 Summary 里的「有测试失败」部分，或日志里带 `[E]` 的行及其下面 20 行 |
| **生成 ios 文件夹** / **设置 App 名称** | 整个步骤的日志 |
| **编译（flutter build ios）** | 从第一个出现 `Error` 或 `error:` 的地方开始往下 50 行；如果有 `Xcode build done` / `Failed to build iOS app`，连同它上面 80 行一起发 |
| **打包 .ipa** | 整个步骤的日志 |
| 运行页面 Summary 里出现「原生液态玻璃工具栏编译失败」 | 不影响出包（已自动退回 Flutter 绘制的工具栏）。想修复的话，发 Summary 里那段 `error:` 内容 |

另外请同时告诉我：日志开头 **Setup Flutter**（subosito/flutter-action）步骤里显示的 Flutter 版本号。

小技巧：日志右上角齿轮 → **Download log archive** 可以下载完整日志压缩包，直接发压缩包也可以。

---

## 三、功能一览

- **花色 × 等级**：单色 / 双色 / 四色 × 简单 / 普通 / 困难 / 大师 / 经典随机
  - 前四个等级的局号都在编译前由求解器验证过有解，再让电脑 AI 每局模拟 200 次，按胜率排序，
    按百分比分成四档（前 25% 简单 … 最后 25% 大师），胜率相同时按平均进度排序。
    - 单色：用「随机贪心 AI」（每步在最好的几种走法里随机挑一个）；
    - 双色、四色：随机贪心几乎从不获胜，改用「短视搜索 AI」——每段只往前想很少几步，
      评估时还带随机失误，所以有的局常赢、有的局几乎赢不了，胜率能拉开差距。
  - 经典随机：完全随机发牌，不保证有解。
- **辅助**：简单（有空列也能发牌，可在设置里打开自动发光提示）、困难（提示 3 次）、大师（撤销 3 次、不能提示）。
- **计分**：开局 500，移动/发牌/撤销各 −1，收一组 +100（撤销收牌扣回）；胜利时乘以花色系数 × 等级系数。
- **操作**：单击自动移动（1.5 秒内连点切换位置）、拖动（跟手、放大、目标高亮、甩动）、长按展开压缩列、
  长按发牌堆、双指轻点撤销、鼠标/触控板悬停高亮、VoiceOver 朗读、减弱动态效果。
- **其他**：每一步自动存档、统计（按花色和等级）、设置（音效、震动、灵敏度、左手模式、四色牌面、大字模式、牌背、背景）、玩法说明、局号/重玩/输入局号。

---

## 四、项目结构

```
lib/
  engine/        规则层（纯 Dart，不依赖 Flutter）
    card.dart          纸牌、花色
    rng.dart           可复现的随机数（同一局号发牌完全相同）
    game_state.dart    规则、计分、撤销、存档
    hints.dart         提示、单击自动移动的目标选择
    difficulty.dart    花色与等级、辅助规则、系数
  solver/        求解器（纯 Dart）
    compact_state.dart 紧凑的牌局表示
    solver.dart        随机贪心 AI、短视搜索 AI、评分、限时搜索求解器
  app/           连接规则与界面：控制器、设置、统计、局号池、震动与音效
  ui/            界面：牌桌、触控、动画、各页面
  main.dart
native/ios/
  AppDelegate.swift    iOS 26+ 原生液态玻璃底部工具栏（编译时复制进 ios/Runner）
tool/
  generate_deals.dart  编译前筛选局号，生成 assets/deals.json
  generate_assets.dart 生成图标（assets/icon/icon.png）和音效（assets/sounds/*.wav）
test/                  单元测试与界面测试
.github/workflows/ios.yml
```

### 在电脑上运行测试（可选）

安装 Flutter 3.50 或更新的稳定版后：

```bash
flutter pub get
flutter test                       # 全部测试
FULL_DEAL_CHECK=1 flutter test test/solver_test.dart   # 逐个验证局号池里的所有局号（较慢）
dart run tool/generate_deals.dart --force --minutes 45 # 重新生成局号池
dart run tool/generate_deals.dart --force --rerate     # 不重新求解，只对现有局号重新评分分档
dart run tool/generate_assets.dart                     # 重新生成图标和音效
```

局号池生成器有总时间上限：某一档凑不够 300 个时，会用已有局号循环补足，不会让编译卡住或失败。
仓库里已附带一份生成好的 `assets/deals.json`；Actions 检测到版本相同、数量足够时会直接跳过生成，
要强制重新生成，可在 **Run workflow** 时勾选「强制重新生成局号池」。
