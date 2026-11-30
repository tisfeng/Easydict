# 改进划词图标窗口复用与隐藏生命周期

- 状态：completed
- 创建日期：2026-12-01
- 负责人：tisfeng
- 关联 Issue/PR：https://github.com/tisfeng/Easydict/issues/1396 · https://github.com/tisfeng/Easydict/pull/1354

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (Medium)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`f614d5272` 在 `fix/selection-popup-after-query` 分支上做了两处修改：一是将 `EZPopButtonWindow` 改为非激活式 `NSPanel` 修复点击激活导致关窗；二是在 `EventMonitor.dismissPopButton()` 中无条件调用 `dismissPopButtonBlock?()` 临时规避 PR #1354 引入的「首次查询后划词图标持续不上屏」。后者依赖对已关闭窗口重复调用 `close` 的副作用，且无法覆盖 `Cmd+A`、`Shift+Click` 等不走 `dismissPopButton()` 的触发路径。

## 目标与范围

- 目标结果：从复用窗口自身生命周期根治「首次查询后不上屏」，保留非激活式 `NSPanel` 修复与 PR #1354 的条件关闭逻辑，并在本机 macOS 27.2.1 上通过悬停、点击、连续划词及 `Cmd+A` 绕过路径实测。
- 允许修改路径：`Easydict/objc/ViewController/Window/PopButtonWindow/EZPopButtonWindow.m`、`Easydict/objc/ViewController/Window/WindowManager/EZWindowManager.m`、`Easydict/Swift/Utility/EventMonitor/Core/EventMonitor.swift` 及本任务 plan/history。
- 同任务 history：`docs/histories/2026-12/2026-12-01-improve-selection-popup-lifecycle.md`
- 用户限制：基于工作树分支 `fix/selection-popup-after-query`（`f614d5272`）修改，不触碰主工作树 `dev`；不 push。
- 非目标：修改翻译服务逻辑、关闭 #1396 或 #1177、新增单元测试（未获授权）。
- 验收标准：
  - `EZPopButtonWindow` 使用 `releasedWhenClosed = NO`、固定 `kCGScreenSaverWindowLevel` 且隐藏路径统一为 `orderOut:nil`。
  - `EZWindowManager.showFloatingWindow:atPoint:` 不绕过 `EventMonitor` 状态清理。
  - `EventMonitor.dismissPopButton()` 恢复调用 `forceDismissPopButton()`。
  - Debug 构建与 `ThrottleGateTests` 通过；本机实测悬停、点击、连续划词及 `Cmd+A` 绕过路径均正常上屏并留存脱敏截图。

## 工作计划

1. 在 `fix/selection-popup-after-query` 工作树中实施 `EZPopButtonWindow.m`、`EZWindowManager.m` 与 `EventMonitor.swift` 修改。
2. 使用专属 DerivedData 运行 `xcodebuild test -only-testing:EasydictTests/ThrottleGateTests` 验证构建与单测。
3. 使用本次 Debug 构建在 Chrome / TextEdit 实测悬停、点击、连续划词与 `Cmd+A` 绕过路径，检查窗口上屏状态并截图。
4. 运行 `review` 技能审查差异，更新 history，归档 plan，创建本地提交。

## 风险与决策

- 采用 `orderOut:nil` + `releasedWhenClosed = NO` + `NSPanel` 后，实测悬停、点击、连续划词及 `Esc` 后直接 `Cmd+A` 绕过路径全部通过，无需回退 `EventMonitor.dismissPopButton()`。
- `EZWindowManager.getShowingMouseLocation` 读取 `self.popButtonWindow.isVisible`；`orderOut:nil` 同步将 `isVisible` 置为 `NO`，行为等价。

## 进度

- [x] 修改 `EZPopButtonWindow.m`、`EZWindowManager.m` 和 `EventMonitor.swift`。
- [x] 完成 Debug 构建与 `ThrottleGateTests` 验证。
- [x] 完成悬停、点击、连续划词与 `Cmd+A` 绕过路径实测及截图。
- [x] 完成代码审查、history 更新、plan 归档与本地提交。

## 验证

- `git diff --check`：通过。
- `xcodebuild test -workspace Easydict.xcworkspace -scheme Easydict -derivedDataPath "$HOME/Library/Developer/Xcode/DerivedData/Easydict-Agent/codex_worktrees_selection-popup-after-query_Easydict" -only-testing:EasydictTests/ThrottleGateTests`（Xcode 27.2）：Debug 构建通过，`ThrottleGateTests` 5/5 通过。
- 本机 macOS 27.2.1 实测（使用本次构建的 `Easydict-debug.app`）：
  - Chrome 悬停模式：4/4 通过（双击与拖选均正常上屏并打开正确选词查询窗）。
  - Chrome 点击模式：4/4 通过（点击图标不提前关窗，4/4 打开正确查询窗）。
  - Chrome 连续划词：8/8 通过（连续 8 次刷新图标位置，末次点击打开当前选词查询窗）。
  - TextEdit `Cmd+A` 绕过路径：通过（第 1 轮 `Cmd+A` 悬停开窗后按 `Esc` 关闭，不点击鼠标直接第 2 轮 `Cmd+A`，图标仍 `on=1` 上屏）。
- 代码审查：核对全部 diff、窗口关闭/隐藏调用链与状态同步，无阻塞或回归发现。
- 环境恢复：测试实例已退出，原偏好与原 Xcode Debug 实例已恢复。

## 完成条件

- 生产代码改动通过 Debug 构建、`ThrottleGateTests`、`git diff --check`、实测验收和代码审查。
- 仅退出本任务启动的 Debug 实例并恢复原调试会话/偏好设置。
- 更新 history，归档本计划到 `docs/exec-plans/completed/2026-12/`，并完成本地提交。
