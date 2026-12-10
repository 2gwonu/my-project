# 对比拍摄集

按 [docs/shooting-list.md](../docs/shooting-list.md) 拍，每个场景一个文件夹（例如 `01_window_portrait/`），里面放：

- `system.jpg`（或 `system.heic`）：系统相机拍的
- `app.jpg`：本 App 拍的成片
- `app.dng`：本 App 同时存的 DNG 原片

CI 每次会用当时的代码把 `app.dng` 重新冲洗一遍，给盲测页面和差距报告用。
这个仓库是公开的：人像不要露正脸，拍之前关掉系统相机的“位置”。
