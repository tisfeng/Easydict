# MDict 外壳样式隔离与 Compact/StyleSheet 兼容

- 状态：completed
- 创建日期：2026-12-03
- 负责人：pi
- 关联 Issue/PR：https://github.com/tisfeng/Easydict/issues/1423

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

`MDictService` 把词典词条 HTML 内联进自己渲染的页面外壳中，外壳上有
`.mdict-section` / `.mdict-summary` / `.mdict-entry` 三个结构元素。词典自带的样式表同样被内联进
同一个文档，且没有任何作用域隔离，因此词典 CSS 中的裸元素选择器会命中外壳本身。

我这边安装的 8 部 MDict 词典中，只有 OALD10 会触发这个问题：它的样式表包含
`details, div.collapse { display: inline-block; width: 100% }`、
`details, …::before { width: 14px; height: 14px }` 与
`details[open] { background-color: rgb(250, 222, 215) }`，另外 `details` 还带有
`background-image: url(data:image/png;…)` 与 `position: relative`。结果是整张词典卡片被压成
14×14 的色块，正文全部不可见。

外壳原来的做法是 `.mdict-section` 等类选择器（特异性 0,1,0），且未声明 `height`、`width`、
`background-image`、`position` 等属性。类选择器的特异性低于 `details[open]`（0,1,1），而漏声明的
属性没有任何保护——只要词典设了就会生效。这是两个独立缺陷，必须同时处理。

同一分支的前序提交已经完成两件事：词条外置 CSS/JS 从 MDX 同目录回退读取（`45819439`）与
Compact/StyleSheet 占位标记展开（`bb24f7ee`）。后者与本问题无关——OALD10 的 header 虽为
`Compact="Yes"`，但 `StyleSheet=""`，展开是空操作。

## 目标与范围

- 目标结果：MDict 外壳的结构与配色不受任何词典样式表影响；现有 7 部词典渲染结果逐像素不变；
  OALD10 恢复正常，整张卡片可见且可滚动。
- 允许修改路径：`Easydict/Swift/Service/Dictionary/MDict/MDictService.swift` 的 `webViewStyle`。
- 同任务 history：`docs/histories/2026-12/2026-12-03-mdict-shell-style-isolation.md`
- 用户限制：不引入 Shadow DOM 或 `scoped` iframe 等结构性重构；不修改 NOPD 音频链接裁剪问题
  （用户已明确选择暂不处理）；不 push、不开 PR；测试新增需另行授权。
- 非目标：修复 NOPD 纯文本音频链接被压成 24px 的独立缺陷；给外壳引入 CSS 层叠层（`@layer`），
  因为 WebKit 版本跨度不确定，收益不足以抵消兼容风险。
- 验收标准：
  - 外壳三元素的 `width`/`height`/`display`/`background-color`/`background-image`/`position`
    不受词典样式影响。
  - 6 部可用词典中除 OALD10 外，渲染截图与改动前逐像素一致。
  - 宿主侧不再依赖 `!important` 压制词典样式（`!important` 只保留给词条内部既有覆盖规则）。

## 工作计划

1. 用独立 WKWebView 探针枚举 `document.styleSheets`，定位哪些规则命中 `html`/`body`/`details`/
   `summary`/`.mdict-entry`。
2. 把外壳选择器从 (0,1,0) 提升到 (0,1,2)，即加 `html body` 前缀，而不是加 `!important`。
   `html` 元素无法被 `html body` 保护，改用 `html:root`（0,1,1）。
3. 补齐外壳缺失的属性声明，包括值为 `auto`/`0`/`none`/`static`/`normal` 的复位项。
4. 用改动前后的两套样式分别渲染 6 部词典，比对盒模型与截图 SHA-256。
5. 构建、核对二进制内实际字符串，启动 Debug 实例。

## 风险与决策

- 选择提高特异性而非 `!important`：`details[open]` 与 `html .mdict-section` 同为 (0,1,1)，
  只靠源码顺序分胜负，而词典样式表永远排在后面，所以 (0,1,1) 不够。`html body` 前缀稳定到
  (0,1,2)，语义也更贴近"这是文档外壳"。
- 根元素必须单独处理：`html body` 不匹配 `html` 自身，OALD10 的 `html { line-height: 1.4 }`
  会继续生效（实测 `lineHeight` 仍为 `22.4px`）。补 `html:root` 后才复位为 `normal`。
- `:root` 只保留 `color-scheme` 与自定义属性。把元素级 `color`/`background-color` 混入 `:root`
  会与自定义属性声明纠缠，可读性差，因此拆到 `html:root`。
- 复位属性宁可写全：`height` 的缺失正是 14×14 的直接成因。凡词典可能设置的属性都显式声明，
  包括 `background-image: none` 与 `position: static`——后者是橙色渐变条漏进来的通道。
- `summary` 上加 `text-transform`/`letter-spacing`/`text-shadow` 复位，防止词典把标题改形。
- 不改渲染模板结构（不给每个 section 单独插 `<style>`）：已确认 OALD10 样式表没有 `html`/`body`
  选择器，模板级隔离没有额外收益，却会扩大 diff 与后续维护面。
- 保留词条内部既有的 `!important`（音频图标尺寸、暗色模式背景）：那些是主动覆盖词典内容，
  与外壳保护是两个方向。

## 进度

- [x] 枚举泄漏规则，确认命中面。
- [x] 提升外壳特异性并补齐复位声明。
- [x] Review 复查发现根元素与 `background-image`/`position` 两处遗漏，已补齐。
- [x] 6 部词典改动前后盒模型与截图比对。
- [x] 构建、二进制字符串核对、启动 Debug 实例。

## 验证

- 探针（`/tmp/oaldcase/audit.swift`）在改动前记录到 `details` 同时被 `.mdict-section` 与
  词典侧的 `details` / `details[open]` / `details,…::before` 命中。
- 改动前后对照渲染（`/tmp/oaldcase/matrix.swift`，460×900，同一份词条 HTML）：
  - OALD10：`details` 16×16 → **431×1423**，`.mdict-entry` 16×26020 → **429×1390**，
    `body` 高 16 → 1423。
  - LDOCE6 / NOPD / cobuild / 简明 / hydcd：盒模型数值完全一致，整页截图 SHA-256 完全相同。
  - 6 部词典 `.mdict-summary` 计算值统一为 `13px`、`rgba(0,0,0,0.03)`；OALD10 的
    `background-image` 由 `data:image/png;…` 变为 `none`，`position` 由 `relative` 变为 `static`。
- 根元素探针（`/tmp/oaldcase/htmlprobe.swift`）：改动前 OALD10 下
  `html { line-height }` 计算值为 `22.4px`（词典 `1.4` 生效），加 `html:root` 后变为 `normal`。
- `xcodebuild build`（Debug，`CODE_SIGNING_ALLOWED=NO`）：BUILD SUCCEEDED。
- 反查构建产物 `Easydict-debug.debug.dylib`：`html:root` 3 次、`html body .mdict-section` 2 次、
  `line-height: normal` 2 次、`background-image: none` 2 次、`position: static` 2 次，
  旧的无前缀 `.mdict-section {` 残留 0 次。
- 未验证：应用内实际查询的屏幕截图。`screencapture` 被 Screen Recording TCC 拒绝
  （`could not create image from display`），`easydict://` URL scheme 由 Release 版注册、Debug 版
  不接管。因此界面验收停留在等价 WKWebView 快照层面，未取得窗口级截图。
- 未运行：新增单元测试。`build-and-test.md` 要求测试新增需用户明确授权，本次未获授权，
  外壳样式亦无既有测试覆盖点；建议后续补一个断言 `resolvedStyle` 不受注入词典 CSS 影响的用例。

## 完成条件

- 6 部词典回归一致，OALD10 恢复正常。
- 构建通过，二进制内容与源码一致。
- history 已写入并链接本计划，计划归档到 `completed/2026-12/`。
