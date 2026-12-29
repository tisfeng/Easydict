## 2026-10-27 | 任务：撤回 Urdu 全窗口镜像，限定结果文本方向

- **Links:** [PR #1374](https://github.com/tisfeng/Easydict/pull/1374)、
  [10-25 全窗口镜像](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-25-urdu-window-rtl.md)、
  [10-27 撤回镜像](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-27-result-text-direction.md)
- **Context:** `Codex / GPT-6 / macOS 27.0.1 / Xcode 27.2 (27B5019j)`

### 目标

切换 Urdu 后应保留原有窗口布局，同时让从右向左的正文可读。

### 关键决策与变更

- 10 月 25 日曾把布局方向传播到菜单、工具栏、查询窗口和截图窗口。10 月 27 日撤回全局镜像，保留语言注册和翻译资源。
- 仅在原生结果文本中调整段落方向和对齐。复制既有段落样式，保留字体、链接、缩进和其他属性。
- Markdown 渲染器标记代码块，避免把代码当成普通段落翻转。HTML 和 WebView 延续文档自身的布局。

### 验证

撤回后 Debug 构建成功，本地化和 Markdown 渲染共 28 项测试通过。早期镜像版的界面结果不用于证明撤回后的布局。
