## 2026-12-01 | 任务：改进划词图标窗口复用与隐藏生命周期

**Links:** [Issue #1396](https://github.com/tisfeng/Easydict/issues/1396) · [PR #1354](https://github.com/tisfeng/Easydict/pull/1354) · [执行计划](../../exec-plans/completed/2026-12/2026-12-01-improve-selection-popup-lifecycle.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (Medium)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

基于 `fix/selection-popup-after-query` 工作树提交 `f614d5272`，将临时在 `EventMonitor.dismissPopButton()` 中无条件调用关闭回调的修法改进为从复用窗口生命周期根治。

### 变更

- `EZPopButtonWindow.m`：保留非激活式 `NSPanel` 与 `hidesOnDeactivate = NO`，补齐 `releasedWhenClosed = NO` 并在初始化时固定 `level = kCGScreenSaverWindowLevel`。
- `EZWindowManager.m`：将 `dismissPopButtonBlock`、`popButtonWindowClicked` 和 `showFloatingWindow:atPoint:` 对划词图标窗口的隐藏统一由 `close` 改为 `orderOut:nil`；展示前先设置 `level` 和 `frameOrigin` 再 `orderFrontRegardless`；`showFloatingWindow:atPoint:` 仅在 `_popButtonWindow.isVisible` 时同步调用 `consumePopButtonActivation` 并隐藏，避免绕过 `EventMonitor` 状态清理或重复操作。
- `EventMonitor.swift`：将 `dismissPopButton()` 恢复为调用 `forceDismissPopButton()`，保留 PR #1354 的条件关闭语义。
- 文档：创建并归档本任务执行计划与本 history 记录。

### 设计意图

复用单例浮层窗口在 AppKit 中应通过 `orderOut:nil` 暂时隐藏，而不是反复 `close` 并依赖下次鼠标按下时再补调一次 `close` 来恢复上屏。统一改为 `orderOut:nil` 并设置 `releasedWhenClosed = NO` 后，既保留了 PR #1354 的条件关闭收益，也覆盖了 `Esc` 后直接 `Cmd+A` 等不经过 `dismissPopButton()` 的触发路径。

### 验证

- `git diff --check`：通过。
- `xcodebuild test -workspace Easydict.xcworkspace -scheme Easydict -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/Easydict-Agent/codex_worktrees_selection-popup-after-query_Easydict" -only-testing:EasydictTests/ThrottleGateTests`：Debug 构建成功，`ThrottleGateTests` 5/5 通过。
- 本机 macOS 27.2.1 实测（本次 Debug 构建）：Chrome 悬停 4/4、点击 4/4、连续划词 8/8 全部通过；TextEdit 第 1 轮 `Cmd+A` 悬停开窗后按 `Esc` 关闭再直接第 2 轮 `Cmd+A` 通过（图标正常 `on=1` 上屏）。
- 代码审查：核对全部源码改动与调用链，未发现缺陷。

### 受影响文件

- `Easydict/objc/ViewController/Window/PopButtonWindow/EZPopButtonWindow.m`
- `Easydict/objc/ViewController/Window/WindowManager/EZWindowManager.m`
- `Easydict/Swift/Utility/EventMonitor/Core/EventMonitor.swift`
- `docs/exec-plans/completed/2026-12/2026-12-01-improve-selection-popup-lifecycle.md`
- `docs/histories/2026-12/2026-12-01-improve-selection-popup-lifecycle.md`

### 后续事项

- 未执行 `git push`；`fix/selection-popup-after-query` 分支保留本地提交待进一步合入 `dev`。
