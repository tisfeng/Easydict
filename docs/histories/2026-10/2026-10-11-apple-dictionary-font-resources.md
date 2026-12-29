## 2026-10-11 | 任务：词典本地资源的读取边界与嵌入预算

- **Links:** [PR #1351](https://github.com/tisfeng/Easydict/pull/1351)、
  [10-05 音频路径](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-05-apple-dictionary-absolute-audio.md)、
  [10-11 字体嵌入](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-11-apple-dictionary-font-resources.md)、
  [10-19 CSS 预算](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-19-css-embedding-budget.md)
- **Context:** `Codex（首轮）；Claude Code（字体大小上限） / GPT-6（首轮）；claude-opus-5-5（字体大小上限） / macOS 27.0.1 / Xcode 27.2 (27B5019j)`

### 目标

朗文发音图标显示方框，部分本地音频无法播放。修复时还要防止大字体和嵌套 CSS 耗尽预算。

### 关键决策与变更

- 绝对和相对音频路径统一解析符号链接，要求目标在该词典 Contents 内。拒绝网络路径、其他 URL scheme 及同前缀的相邻目录。
- 处理 @font-face 的引号和多个来源，限制单个字体大小，避免把整套正文字体编码到词条中。
- 嵌套 CSS 先独立计算开销，只在最终样式通过预算校验后合并缓存。失败时外层预算、缓存和递归状态不变。

### 验证

真实朗文 test 词条仍嵌入 2 份字体和 39 处音频。现代汉语词典的“好”约 11.7 KB，未额外嵌入大字体。
CSS 预算失败和嵌套边界当时仅做语义审查，未做真实词典界面验收。
