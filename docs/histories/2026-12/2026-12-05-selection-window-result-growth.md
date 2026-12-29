## 2026-12-05 | 任务：屏幕底部的划词结果增长

- **Links:** [Issue #1386](https://github.com/tisfeng/Easydict/issues/1386)、
  [12-05 屏幕边缘实测](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-05-selection-window-result-growth.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2 (27B52)`

后续[将第二档降至 70%](https://github.com/tisfeng/Easydict/commit/0df741a21eb02300c3452a3ad555553ecd2176bf)，划词和截图翻译共用 40% 和 70% 两档。

### 目标

开窗预留过多空间会使短译文远离选区，逐片上移又会使长译文持续跳动。

### 关键决策与变更

- 先按当前内容定位，只有实际高度触底才移动。按导致本轮增高的结果分类，整批响应按需上移，流式响应分档预留。
- 先后试过半屏、三分之二和每次最多增加三分之一。本轮采用可见屏高的 40% 和 80%，仍受配置及可见区域限制。
- 同轮混合增高时整批结果优先。现行边界见[窗口定位与增长](../../design-docs/query-window-placement.md)。

### 验证

旧版与一次中间方案对照，首次顶边由 Y 575 移到 910，靠近选区 335 pt。混合样本两类响应仅相差约 4 ms。
仅用单屏和划词快捷键验收，未覆盖 Chrome 浮标、图钉或多屏。后续调整至 70% 时通过 26 项定向测试，未补界面验收。
