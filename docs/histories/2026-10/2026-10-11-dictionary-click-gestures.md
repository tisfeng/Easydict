## 2026-10-11 | 任务：表格手势拦截词典网页发音

- **Links:** [PR #1351](https://github.com/tisfeng/Easydict/pull/1351)、
  [10-11 手势对照](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-11-dictionary-click-gestures.md)
- **Context:** `Codex / GPT-6 / macOS 27.0.1 / Xcode 27.2 (27B5019j)`

### 目标

朗文音频已嵌入，鼠标事件也命中了 WKWebView，但 iframe 没有收到 click。

### 关键决策与变更

- 把页面移出表格或移除表格单击手势后可播放，恢复原代理又会失败。由此将故障定位在手势仲裁阶段。
- 在 macOS 27 及以后，命中网页时让表格单击手势退出识别，其余交给原代理。布局和手势重建后重新检查，避免重复包装。

### 验证

5 项 Apple Dictionary 测试通过。真实坐标点击英音、美音和例句均收到 click 和 playing，滚动后仍可播放。
