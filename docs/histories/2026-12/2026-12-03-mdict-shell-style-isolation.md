## 2026-12-03 | 任务：隔离 MDict 外壳样式，修复 OALD10 整卡塌陷

**Links:** [Issue #1423](https://github.com/tisfeng/Easydict/issues/1423) ·
[plan](../../exec-plans/completed/2026-12/2026-12-03-mdict-shell-style-isolation.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

导入 OALD10（Oxford Advanced Learner's Dictionary 10th）后 MDict 结果整卡渲染异常，需要定位并修复；
用户已同意先做完整的泄漏面审计。

### 变更

- `MDictService.webViewStyle`：外壳选择器 `.mdict-section` / `.mdict-summary` / `.mdict-entry`
  及其派生规则统一加 `html body` 前缀，特异性由 (0,1,0) 提升到 (0,1,2)。
- 根元素改用 `html:root`（0,1,1），因为 `html body` 不匹配 `html` 自身。
- 补齐外壳缺失的属性声明：`width`/`height: auto`、`padding: 0`、`border: 0`、
  `font-size: 16px`、`line-height: normal`、`position: static`、`background-image: none`、
  `text-transform`/`letter-spacing`/`text-shadow` 复位。
- 新增注释说明两个独立成因（特异性不足与属性漏声明），以及为何不加 `!important`。
- 无测试变更：`build-and-test.md` 要求新增测试需用户明确授权，本次未获授权。

### 设计意图

词典词条 HTML 与词典自带样式表被内联进同一个文档，外壳元素与词条内容共享同一个 CSS 作用域。
OALD10 的样式表含裸元素选择器 `details`、`details[open]`、`summary` 和一条 `::before` 尺寸规则，
还有 `background-image: url(data:image/png;…)` 与 `position: relative`，全部命中并改写外壳。

分两层处理，保留扩展边界：

- **特异性层**：`details[open]` 是 (0,1,1)，比原 `.mdict-section`（0,1,0）高；而 `html .mdict-section`
  同样只有 (0,1,1)，只能靠源码顺序取胜，但词典样式表永远排在后面。改用 `html body` 前缀拿到
  (0,1,2)，不依赖顺序。`!important` 留给词条内部的主动覆盖（音频图标尺寸、暗色模式），
  两个方向不混用。
- **完整性层**：漏声明的属性无论选择器多特异都不受保护。`height` 的缺失就是 14×14 的直接成因，
  `background-image` 的缺失让纪录片式渐变条漏进标题栏。凡词典可能设置的属性一律显式声明复位值。
- **根元素层**：`html body` 保护不到 `html` 自身，OALD10 的 `html { line-height: 1.4 }` 仍会生效
  （实测 `22.4px`）。补 `html:root` 后才复位为 `normal`。`html` 的高度随之由 1537 变为 1423，
  这是词典行高泄漏被消除后的正确结果。

不引入 Shadow DOM / `scoped` iframe：本次成因已能在现有渲染结构内收敛，结构性隔离会扩大改动面。
也不给每个 section 单独插 `<style>`：已确认 OALD10 样式表没有 `html`/`body` 选择器，模板级隔离
没有额外收益。

### 验证

- 探针枚举 `document.styleSheets`（改动前）：`details` 同时被 `.mdict-section`、词典侧 `details`、
  `details[open]`、`details,…::before` 命中。
- 对照渲染 6 部词典（460×900，同一份词条 HTML，改动前后两套样式）：
  - OALD10：`details` 16×16 → **431×1423**，`.mdict-entry` 16×26020 → **429×1390**，body 高 16 → 1423。
  - LDOCE6 / NOPD / cobuild / 简明 / hydcd：盒模型完全一致，**整页截图 SHA-256 完全相同**（IDENTICAL）。
  - 6 部词典 `.mdict-summary` 计算值统一 `13px` / `rgba(0,0,0,0.03)`；OALD10 `background-image`
    `data:image/png;…` → `none`，`position` `relative` → `static`。
- 根元素探针：改动前 OALD10 `html` 的 `line-height` 计算值 `22.4px`（词典 `1.4` 生效），
  加 `html:root` 后为 `normal`。
- `xcodebuild build`（Debug，`CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""`）：
  **BUILD SUCCEEDED**。
- 反查 `Easydict-debug.debug.dylib`：`html:root` ×3、`html body .mdict-section` ×2、
  `line-height: normal` ×2、`background-image: none` ×2、`position: static` ×2，
  旧的无前缀 `.mdict-section {` 残留 0。
- 启动 Debug 实例（PID 28947，`com.izual.Easydict-debug`），dylib 时间戳 14:21。
- 未验证：应用窗口级截图。`screencapture` 被 Screen Recording TCC 拒绝
  （`could not create image from display`），`easydict://` 由 Release 版注册、Debug 版不接管；
  界面验收停留在等价 WKWebView 快照层面。

### 受影响文件

- `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`
- `docs/exec-plans/completed/2026-12/2026-12-03-mdict-shell-style-isolation.md`
- `docs/histories/2026-12/2026-12-03-mdict-shell-style-isolation.md`

### 后续事项

- 建议补一个外壳样式隔离的单元测试（断言注入词典 CSS 后 `.mdict-section` 的计算值不变），
  需用户授权后新增。
- NOPD 纯文本音频链接被压成 24px 的独立缺陷仍记录在
  [Issue #1424](https://github.com/tisfeng/Easydict/issues/1424) 补充段，用户已选择暂不处理。
- 长期可考虑 Shadow DOM 隔离，彻底消除词典 CSS 对外壳的可见性。
