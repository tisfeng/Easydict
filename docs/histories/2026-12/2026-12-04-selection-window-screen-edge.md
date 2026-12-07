## 2026-12-04 | 任务：修复屏幕边缘的划词查询窗口截断

**Links:** [Issue #1386](https://github.com/tisfeng/Easydict/issues/1386)、[Issue #1433](https://github.com/tisfeng/Easydict/issues/1433)、[PR #1327](https://github.com/tisfeng/Easydict/pull/1327)、[执行计划](../../exec-plans/completed/2026-12/2026-12-04-selection-window-screen-edge.md)、[定位设计](../../design-docs/query-window-placement.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

复现靠近屏幕底部的划词窗口裁切。试用统一预留 480 pt 后，改为分开处理整批和增量结果，
并将长期定位规则保存到项目设计文档。任务文件保留在本地暂存区。

### 变更

- 普通结果沿用鼠标落点，随后按需上移；含增量服务的自动查询按目标屏可见区域、配置上限和首屏内容确定初始顶边。
- 区分服务的增量能力和实际配置。OpenAI 兼容服务关闭流式开关时，与其他整批返回的服务采用同一布局。
- 增量查询保持顶边，手动展开增量服务时使用当前顶边。水平位置沿用原有鼠标定位和可见区约束。

### 设计意图

2.25.0 首次包含 `b95940131`，其固定顶边适合持续更新。统一预留的试验表明，短译文会离选区更远，
横向避让还会改变窗口落点。现按返回方式处理，仅对鼠标定位的自动增量查询按目标屏半高预留空间。
测量初始内容高度时独立于旧窗口顶边，避免沿用上一轮低视口。

### 验证

- `git diff --check`：通过。
- `agent-xcodebuild.sh test` 定向运行 Reverse Translation 和 Markdown Renderer，最终构建 35 项通过。
- 独立界面验收用 Chrome 的公开样本和本地 OpenAI 兼容测试服务，对同一实例切换 JSON 与 SSE 返回。
  同一右下落点的 X 为 1322 pt。三次整批结果使窗口高度从 292 pt 增至 781 pt，底边保持在 1117 pt。
  开启 SSE 时，窗口初始顶边为 575 pt，内容向下增至可见区域内的 542 pt，顶边始终保持在 575 pt，
  滚动可以读到末句。受控响应仅用于验证布局。
- 审查复核了本地语言预估、正式分派前固定顶边的顺序，以及服务类型和实际配置的区分。

### 受影响文件

- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.h`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryWindow.h`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryWindow.m`
- `Easydict/objc/ViewController/Window/WindowManager/EZWindowManager.m`
- `Easydict/Swift/Service/Model/QueryService.swift`
- `Easydict/Swift/Service/OpenAI/BaseOpenAIService.swift`
- `docs/design-docs/query-window-placement.md` 及设计索引、文本选择文档链接。
- `docs/exec-plans/completed/2026-12/2026-12-04-selection-window-screen-edge.md`

### 后续事项

- M5、多屏、原生 Chrome 新标签页按钮和手动展开增量服务待复测。两次手动场景追加验证均停在浮标未出现，
  Issue #1396 保留点按图标后无窗口的跟踪。
