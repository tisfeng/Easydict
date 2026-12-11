## 2026-12-03 | 任务：修复 COCA 词性句点单独换行

**Links:** [issue](https://github.com/tisfeng/Easydict/issues/1424) ·
[plan](../../exec-plans/completed/2026-12/2026-12-03-mdict-coca-pos-width.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

COCA Frequency 60000 的词性后面出现一个孤立的红点，只有部分词条出现。用户指出同一份 mdx 在手机
端欧路词典显示正常，怀疑是 mdx 文件本身的问题，若确认则愿意修改 mdx。用户随后选择方案 A，即只改
应用代码。

### 根因

不是文件损坏，是**字典脚本与应用字号缩放的执行顺序冲突**。

COCA 词条内嵌 jQuery 2.1.4，加载后执行 `maxWidth(".pos")`：用 `.width()` 量出最宽词性的自然
宽度 `48.83px`，取整后一次性写入内联 `width: 49px`，让各词性的 `RANK` 列纵向对齐。应用在页面
渲染**之后**才注入 `changeWebViewBodyFontSize(fontSizeRatio)`（`EZWebViewManager.m`），把 `body`
字号改成百分比。`em` 基准随之放大，但宽度已被内联 px 冻结，`#C80021` 的
`.pos:after { content: "." }` 放不下，换行成单独一行，看起来就是一个孤立的红点。

实测边界（460px 视口、`challenge` 词条）：

| 字号比例 | 1.0 | 1.1 | 1.2 | 1.3 | 1.4 |
| --- | --- | --- | --- | --- | --- |
| `.pos` 高度 | 18 ✅ | 42 ❌ | 46 ❌ | 48 ❌ | 54 ❌ |

本机 Debug 偏好 `EZConfiguration_kTranslationControllerFontKey = 1`，即比例 1.1，所以必然复现。
这也解释了早期在默认比例下反复无法复现的原因。

欧路词典不注入字号比例，jQuery 量到的就是最终宽度，因此同一 mdx 在其上正常——这与「文件损坏」
无关。

### 变更

`MDictService.webViewStyle` 追加一条严格限定作用域的覆盖：

```css
html body .mdict-entry .coca .pos {
  width: auto !important;
  min-width: 3em;
}
```

### 设计意图

- `width: auto !important`：覆盖的是脚本写入的内联 `style`，内联样式优先级高于任何选择器，
  因此这里的 `!important` 是必需的。它与「外壳保护不得使用 `!important`」的规则不冲突：那条
  规则针对的是选择器特异性竞争，这里对抗的是内联样式。
- `min-width: 3em`：只放开宽度会让 `noun`（53px）与 `verb`（49px）宽度不等，`RANK` 列错开
  **4px**，恰恰破坏了字典脚本想达成的对齐，是以修 bug 的方式引入回归。改用 `em` 单位的最小宽度
  恢复对齐，同时因为 `em` 随字号缩放，不会再出现「冻结值追不上字号」的原问题。
- 作用域 `html body .mdict-entry .coca .pos`：`.coca` 只出现在 COCA 这一部字典（8 部排查确认），
  且不影响 `.word` / `.rank` / `.pos-percent`。
- 不改 mdx：修改字典只能修本机一份文件，需重打包且有风险；应用侧修复对所有用户生效。

### 验证

- 快照回归（460×1200，整页 PNG SHA-256，改动前后两套样式）：
  `LDOCE6` / `NOPD` / `cobuild` / `827简明` / `hydcd` / `OALD10` 全部 **IDENTICAL**，
  `COCA` 如预期 **DIFFERS**。
- 字号比例矩阵（1.0 / 1.1 / 1.2 / 1.3 / 1.4）：`.pos` 高度 `18 / 21 / 23 / 24 / 27`，无换行；
  `RANK` 左边界错位 `1 / 0 / 0 / 0 / 0 px`。比例 1.0 的 1px 为子像素舍入，视觉不可见。
- 探针确认 `.coca` 仅存在于 COCA 词条，其余 7 部为 0。
- 单元测试：`EasydictTests` 513 项，489 通过、61 失败，失败项全部是 OCR 与 DeepL 联网等既有
  环境用例，**MDict 相关失败 0**。
- `xcodebuild build`（Debug，`CODE_SIGNING_ALLOWED=NO`）：**BUILD SUCCEEDED**；反查
  binary 含 `min-width: 3em` 1 处。Debug 实例已重启（PID 36953）。
- 界面验证：等价 WKWebView 快照确认句点回到行内、`RANK` 对齐。未做应用窗口级截图：
  `screencapture` 受 Screen Recording TCC 限制，`easydict://` 由 Release 版注册。

### 受影响文件

- `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`
- `docs/exec-plans/completed/2026-12/2026-12-03-mdict-coca-pos-width.md`
- `docs/histories/2026-12/2026-12-03-mdict-coca-pos-width.md`

### 后续事项

- COCA 脚本用 px 冻结宽度的写法本身仍不可靠，目前只在应用侧兜底。若上游愿意改，把
  `maxWidth(".pos")` 换成 `min-width` 或 `em` 才是彻底方案。
