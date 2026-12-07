## 2026-12-08 | 任务：修复截图翻译窗口贴底截断

**Links:** [Issue #1440](https://github.com/tisfeng/Easydict/issues/1440) · [执行计划](../../exec-plans/completed/2026-12/2026-12-08-screenshot-query-window-edge.md)

### 执行上下文

- **Agent Name:** `/root`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

修复靠近屏幕边缘时截图翻译窗口展开不足的问题，沿用划词窗口已采用的整批和流式补位规则。

### 变更

- 截图捕获回调携带截图所在屏幕与落点。鼠标定位且未钉住的截图翻译窗口开窗时记录增长锚点。
- OCR 原文与合并请求的译文按实际增高来源进入同一布局流程。OCR 转入自动翻译时保留两个流式档位的进度。
- 更新[查询窗口定位规则](../../design-docs/query-window-placement.md)。

### 设计意图

短内容保持靠近截图选区。内容触底时，根据本轮增高来源决定需要上移多少，连续流式输出共享有限的上移次数。

### 验证

- Debug 构建和 26 项串行定向测试通过。项目的既有 SwiftLint 错误阻挡常规构建，改用现有构建参数执行测试；
  三个改动的 Swift 文件通过严格 SwiftLint，Markdown 链接和差异空白检查通过。
- 确认本次构建可启动。全局截图快捷键未能由自动化触发，窗口补位、滚动和副屏行为仍待界面实测。

### 受影响文件

- `Easydict/Swift/Feature/Screenshot/Screenshot/Screenshot.swift`
- `Easydict/Swift/Feature/Screenshot/Screenshot/ScreenshotOverlayView.swift`
- `Easydict/Swift/Service/OpenAI/StreamService+OCRTranslation.swift`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `Easydict/objc/ViewController/Window/WindowManager/EZWindowManager.m`
- `docs/design-docs/query-window-placement.md`

### 后续事项

- 补测屏幕底角短译文、流式两档补位、混合返回和副屏。
