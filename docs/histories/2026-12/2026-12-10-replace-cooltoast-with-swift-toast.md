## 2026-12-10 | 任务：无主窗口时的 OCR 提示与窗口层级

- **Links:** [PR #1453](https://github.com/tisfeng/Easydict/pull/1453)、
  [12-10 提示测量](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-10-replace-cooltoast-with-swift-toast.md)
- **Context:** `Antigravity / Gemini 4 Neon / macOS 27.2.1 (26B131) / Xcode 27.2 (27B52)`

### 目标

空白区域 OCR 曾弹出宽 800 pt 的提示。静默操作可能没有可承载提示的应用窗口。

### 关键决策与变更

- 用独立非激活面板承载提示，按内容测量尺寸，避免要求查询窗口先出现。
- 浮窗和置顶窗口可能遮挡提示。引入 MacToast 时将窗口层级放在组件内部处理，应用只负责调用。

### 验证

早期版本测得中文提示 259 × 52 pt、英文 378 × 52 pt、短文案 82 × 36 pt。
后续版本构建通过。上述尺寸不是最终版截图，未完成多屏、全屏、点击穿透和置顶窗口下的交互验收。
