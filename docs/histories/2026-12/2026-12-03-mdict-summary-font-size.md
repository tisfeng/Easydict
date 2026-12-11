## 2026-12-03 | 任务：缩小 MDict 字典标题字号

<!-- 文件名：2026-12-03-mdict-summary-font-size.md；命名规则见 docs/histories/README.md 的“命名与 slug”。 -->

**Links:** [#1423](https://github.com/tisfeng/Easydict/issues/1423)（同批 MDict 渲染改进）、commit `bb24f7ee`

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

MDict 渲染结果中字典标题字号偏大，希望与 Service 标题一致。

### 变更

- `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`：`.mdict-summary`
  的 `font-size` 由 `18px` 改为 `13px`，并注明对齐 `EZResultView` 的 13pt Service 标题。

### 设计意图

Service 标题在 `Easydict/objc/ViewController/View/ResultView/EZResultView.m:283`
使用 `[NSFont systemFontOfSize:13]`。WKWebView 在 macOS 上不会对 CSS px 做
设备缩放，实测同一文本 `font-size:13px` 与 AppKit `systemFontOfSize:13` 的排版盒
完全一致（宽 90.292、高 16.000，四项数值误差 0），因此直接写 `13px` 即可精确对齐，
无需引入 pt 换算或 `-webkit-text-size-adjust`。

改动只作用于 `.mdict-summary`，`.mdict-entry` 的正文与 16px 音频图标规则不受影响。

### 验证

- `xcodebuild build`（Debug，命令行覆盖签名）：`BUILD SUCCEEDED`。
- WKWebView 实测字宽高：`13px` → 90.2918 / 16；AppKit `systemFontOfSize:13` → 90.292 / 16。
- 渲染对比截图：18px 与 13px 并排，标题明显收紧且与 Service 标题同级。
- 二进制检查：`font-size: 13px` 命中 1 次，`font-size: 18px` 命中 0 次。
- 手动检查：Debug 应用重启后加载新构建，MDict 结果卡片标题渲染为 13px。

### 受影响文件

- `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`

### 后续事项

- None
