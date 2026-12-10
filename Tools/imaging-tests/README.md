# 成像测试

每次推送代码，GitHub Actions 会自动：
1. `make_dngs.py`：生成“已知正确答案”的测试 DNG（色卡、各 ISO 噪声、渐变、白色房间、暗房间、黑布、雪地、夜景）。
   颜色来自 X-Rite 色卡实测光谱（BabelColor）+ CIE 标准光源（`make_materials.py` 预先算好存在 `materials.json`）。
2. 在 iOS 模拟器里用 App 的真实代码（`Tests/ImagingTests.swift`）冲洗这些 DNG，原片 + 全部风格。
3. `analyze.py`：逐块对答案，写 `report.md` 和拼图，连同全部成片一起上传为 `imaging-report`。

报告也会直接显示在 Actions 运行页面的 Summary 里。
