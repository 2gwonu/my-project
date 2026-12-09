# 自动亮度 / 自动白平衡的标定脚本

App 里 `AutoExposure` 和 `AutoWhiteBalance` 的参数是用这里的脚本，在专业数据上标定和检验的（Python 复刻了 App 的算法）。

数据：
- **MIT-Adobe FiveK**（https://data.csail.mit.edu/graphics/fivek/）：5000 张单反 RAW，每张有 5 位专业修图师在 Lightroom 里调好的成品。
  按固定间隔抽样（`awk 'NR%50==1'` 和 `awk 'NR%50!=1 && NR%16==5' | head -300`，共约 400 张，有效 318 张）。
- **raw.pixls.us** 的 iPhone DNG：核对 iPhone 与单反 RAW 数据刻度是否一致（相差约 0.1 档）。

步骤（`FIVEK_DIR` 指向数据目录，需要 `pip install rawpy exifread pillow numpy`）：
1. `fk_fetch.py sample.txt`：下载 DNG → 缩小的线性 Display P3（保存 npz 后删除 DNG）+ 5 位修图师的缩略图；
2. `fk_exif.py`：读每张 DNG 的 ISO / 快门 / 光圈；
3. `expo.py` / `opt.py`：旧测光的误差和参数搜索；`absl.py`：修图师的曝光与场景绝对亮度的关系；
4. `opt2.py` → `refine.py`：加入场景绝对亮度后的随机搜索 + 局部细调，5 折交叉验证；`final.py`：最终参数的分场景结果；
5. `wb.py` / `wb2.py`：修图师相对相机白平衡的调整，与 App 去偏色算法的各种方案比较。

结果（写在 `AutoExposure.swift`、`AutoWhiteBalance.swift` 的注释里）：
- 曝光：平均相差 0.48 档（修图师彼此之间 0.48 档）；相差超过 1 档的照片 9%（旧版 22%）。
- 白平衡：只在 4000K 以下的暖光去黄、不去蓝，误差 0.130（不校正 0.132，旧版 0.156）。
