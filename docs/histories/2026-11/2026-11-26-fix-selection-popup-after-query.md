## 2026-11-26 | 任务：修复划词图标重复显示和点击

**Links:** [PR #1354](https://github.com/tisfeng/Easydict/pull/1354) · [执行计划](../../exec-plans/completed/2026-11/2026-11-26-fix-selection-popup-after-query.md)

### 执行上下文

- **Agent Name:** Codex
- **Model:** GPT-6
- **Environment:** macOS 27.2.1 / Xcode 27.2 (27B52)

### 用户请求

拆分验证 `75b2e6458` 的改动，定位并修复首次查询后划词图标持续不上屏，在本机验证连续划词、点击和悬停。

### 变更

- 普通关闭通过原有忽略判断后，重置临时状态并调用窗口关闭回调。强制关闭沿用可见标记保护。
- 将划词图标窗口改为非激活式 `NSPanel`，并保留由划词事件监听决定何时隐藏的行为。

### 设计意图

首次图标激活先清空可见标记。普通关闭仍需触达复用窗口，拆分对照确认恢复此回调可消除持续失效。点击跟踪显示原窗口在按下时激活 Easydict，应用切换回调随后在抬起前关闭图标。非激活式面板消除了这次激活，应用切换清理继续有效。

### 验证

- `xcodebuild test -testPlan Default -only-testing:EasydictTests/ThrottleGateTests` 通过，5 个测试通过。
- Chrome 本地固定文本，点击和悬停各 4/4 打开对应查询窗。连续 8 次交替划词均显示图标，最后点击查询文本正确。截图已保存到仓库外。
- 首轮较快的合成拖选出现两次 Chrome 返回空选区，随后继续正常。最终复测在鼠标抬起前等待选区更新。
- `git diff --check` 及 Review 通过。

### 受影响文件

- `Easydict/Swift/Utility/EventMonitor/Core/EventMonitor.swift`
- `Easydict/objc/ViewController/Window/PopButtonWindow/EZPopButtonWindow.h`
- `Easydict/objc/ViewController/Window/PopButtonWindow/EZPopButtonWindow.m`
- [执行计划](../../exec-plans/completed/2026-11/2026-11-26-fix-selection-popup-after-query.md)

### 后续事项

- 未对其他 macOS 版本及 Issue #1396 的 2.27.0 发布版复现条件作出结论。
