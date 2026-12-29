## 2026-12-01 | 任务：划词触发、光标事件与浮层复用

- **Links:** [Issue #1396](https://github.com/tisfeng/Easydict/issues/1396)、[PR #1354](https://github.com/tisfeng/Easydict/pull/1354)、
  [08-29 截图辅助进程](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-08/2026-08-29-screenshot-overlay-force-get-skip.md)、
  [10-06 光标事件](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-06-selection-cursor-lifecycle.md)、
  [12-01 面板复用](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-01-improve-selection-popup-lifecycle.md)
- **Context:** `Antigravity / Gemini 4 Neon (Medium) / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

截图双击、光标变化和重复查询都可能让划词浮层在错误的时机出现或消失。

### 关键决策与变更

- 飞书截图辅助进程在前台时，双击可能触发自动取词，干扰剪贴板操作。早期处理只对特定辅助进程跳过自动触发。
- 将 cursorUpdate 当成普通输入会误走关闭分支。停止监听需同时使延迟触发和在途取词失效，防止旧回调重新显示浮层。
- 复用的非激活面板通过 orderOut 隐藏，保留实例。反复 close 再靠下一次点击补救会破坏显示生命周期。

### 验证

12 月连续划词 8 次均通过。TextEdit 中 Cmd+A 悬停开窗、Esc 关闭、再次 Cmd+A，图标正常显示。8 月飞书截图双击复制未在真实场景复验，两项证据不能互相替代。
