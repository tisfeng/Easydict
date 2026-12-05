## 2026-12-04 | 任务：修复 PR #1431 的 Codex 审查发现

<!-- 文件名：2026-12-04-mdict-review-fixes.md -->

**Links:** [PR #1431](https://github.com/tisfeng/Easydict/pull/1431)、[计划](../../exec-plans/completed/2026-12/2026-12-04-mdict-review-fixes.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

先只读分析 PR #1431 上的三条 Codex 自动审查意见，确认后按分析修复。

### 变更

- `dataURI(for:)` 的资源来源由 `lookupResource` 改为 `resourceData`，使图片与音频也走
  MDD → sidecar 的二级回退。此前回退只覆盖 CSS 与 JS 文本资源。
- `inlinedSidecarPaths` 改为 lookup 级作用域，由 `resolveLinks(in:)` 每次清空；抽出
  `sidecarURL(for:)` 供分辨率复用，并在 `stylesheetText(for:)` 缓存命中时补记本次引用，
  避免 base-name 回退重复注入。
- `localStylesheetText()` 拆开「文件是否存在」与「本次 lookup 是否已内联」两个判断：
  前者是词典级事实（`didProbeLocalStylesheet` + `localStylesheetURL`），后者是 lookup 级
  事实。移除只写不读的 `didLoadLocalStylesheet`。
- `resolveLinks(in:)` 参数由拼接后的 `String` 改为记录数组 `[String]`；compact 占位符按
  记录逐个展开后再拼接，`pendingPair` 不再跨记录泄漏。`lookup()` 同步调整。
- 新增 3 个单测：跨记录 compact 展开、base-name 回退不被前一条词条关闭、sidecar 图片与
  音频经 data URI 内联。

### 设计意图

三条 finding 是同一个作用域错误的三种表现：把一次 lookup 的事实存进了词典实例，
或在错误的层级做展开。修复统一按「事实属于哪一级」重新分配状态，而不是给现有逻辑打补丁。

`didProbeLocalStylesheet` 单独保留是有意的：文件是否存在确实属于词典级事实，跨 lookup 复用
可以省掉每条词条一次文件系统探测；而「是否已内联」属于 lookup 级事实，必须每次重置。

`dataURI(for:)` 的负缓存语义在改动后自动收紧：`resourceData` 内部先查 MDD 再查 sidecar，
两者都失败才标记 missing，因此不会因为 MDD 缺失就永久跳过 sidecar。

### 验证

- `agent-xcodebuild.sh test -only-testing:EasydictTests/MDictReaderTests`：38/38 通过
  （原 35，新增 3）。
- `agent-xcodebuild.sh test`：520 tests / 62 issues，与基线 515 tests / 62 issues 的失败项
  完全一致，全部是既有 OCR 相关用例，与本次改动无关。
- 8 词典逐字节基线（`827简明`、`LDOCE6`、`NOPD`、`cobuild`、`OALD10`、`COCA`、`MED2`、
  `hydcd`）：修复前后 **8/8 完全一致**。
- 6 词典汇总表（`len`/`link`/`script`/`style`/`dataIMG`/`dataAUD`）：修复前后完全一致。
- `agent-xcodebuild.sh build`：BUILD SUCCEEDED。
- 唯一告警 `MDictReaderTests.swift` 的 `type_body_length` 在基线中已存在（基线 823 行时
  同样报一次），本次只增加行数，未引入新的告警类型。

### 受影响文件

- `Easydict/Swift/Service/Dictionary/MDict/MDictDictionary.swift`
- `EasydictTests/Service/MDictReaderTests.swift`
- `docs/exec-plans/completed/2026-12/2026-12-04-mdict-review-fixes.md`

### 后续事项

- 8 词典基线全部一致，说明本次修复针对的场景（sidecar 图片/音频、跨记录 compact、混合
  `<link>` 词条）在当前已安装词典中没有实例。行为正确性由新增单测覆盖。
- 值得构造一个 sidecar 图片与音频的真实词典做 GUI 验证，但当前没有这样的素材。
- PR #1431 的三条审查线程仍为 open，需要在推送修复后逐一回复并 resolve。

---

## 第二轮审查（同一提交 `afb9bbc7` 之后）

### 背景

推送 `afb9bbc7` 并 resolve 首轮三条线程后，Codex 对修复后的代码重新审查，又提出 4 条 P2。
逐条核实全部成立，其中第 2 条是首轮修复自身引入的回归。

### 变更

- **CSS 相对路径基目录**：`sidecarURL(for:relativeTo:)`、`resourceData(for:relativeTo:)`、
  `dataURI(for:relativeTo:)`、`replaceCSSResources(in:baseDirectory:)` 增加基目录参数。
  加载自 `css/theme.css` 的样式表，其 `url(flag.png)` 相对 `css/` 解析；越界校验仍以
  MDX 目录为界，`css/../../x.png` 依旧被拒绝。新增 `directoryPath(of:relativeTo:)`。
- **样式表来源标记**：样式缓存由 `[String: String]` 改为值 + 平行字典
  `stylesheetSidecarPaths`。只有真正读自旁车的样式表才抑制 base-name 回退。
  此前缓存命中分支无条件 `sidecarURL(for:)` 并插入 `inlinedSidecarPaths`，
  导致 MDD 与旁车同键时，缓存预热后回退被永久关闭、同一次查询前后渲染不同。
- **video MIME**：`mimeType(for:)` 新增 `mp4`/`m4v`/`m4v`、`mov`、`ogv`、`webm`。
  此前 `<video src>` 落到 `application/octet-stream`，`video/` 分支永远不命中，
  资源被计入 512 KB 的 `other` 池。
- **字体独立预算**：新增 `fontDataURIBytesPerLookup = 1536 * 1024` 与 `font/` 分类。
  字体若留在 `other` 池，额度会从原先共享的 1.5 MB 降到 512 KB，使原本能内联的
  webfont 退化。同时补 `woff`/`woff2`/`ttf`/`otf` 映射。

### 新增测试（5 条）

- `testSidecarStylesheetResolvesURLsFromItsOwnDirectory`
- `testSidecarStylesheetRejectsEscapingURL`
- `testMDDStylesheetKeepsBaseNameFallback`
- `testVideoUsesMediaBudget`
- `testFontUsesItsOwnBudget`

测试 fixture 的 `makeSidecarFixture` 支持写入子目录。

### 验证

- `MDictReaderTests`：43/43 通过（38 → 43）。
- 8 词典逐字节基线与 6 词典汇总表：与 PR head 完全一致。
- `build`：BUILD SUCCEEDED。
- 遗留 warning：`MDictDictionary.swift` 的 `file_length`（948/900）与 `type_body_length`
  （503/500）。error 阈值为 1600/1200，不阻塞构建。尝试把 HTML 重写扩展拆到新文件时，
  需要放开 `dataURI`、`inlinedSidecarPaths` 等一批 `private` 成员，封装代价高于收益，
  因此撤回拆分。

---

## 第三轮审查（rebase 到最新 `dev` 之后）

### 背景

把 `fix/mdict-rendering` rebase 到最新 `dev` 后，Codex 又提出 3 条 P2，均核实成立。

### 变更

- **缓存身份包含解析目录**：`resourceCacheKey(for:relativeTo:)` 增加目录限定。
  两个子目录的样式表若都引用 `url(icon.png)`，裸键会让后一个命中前一个目录的
  data URI；负缓存同理，某个目录 miss 会让另一个目录的同名资源被整体跳过。
  目录限定只加在 `dataURI` 上：样式表本身按 DOC 查找，与所在目录无关。
- **BMP/ICO 归入图像池**：`mimeType(for:)` 补 `bmp` → `image/bmp`、`ico` →
  `image/x-icon`。此前落到 `application/octet-stream`，进入 512 KB 的 `other` 池，
  介于此值与 1.5 MB 图像上限之间的图片会停止内联。仓库内
  `AppleDictionary.swift:403` 同样把这两种格式当作图像。
- **history 链接层级**：`docs/histories/2026-12/` 下 5 个文件的计划链接由
  `../exec-plans/` 改为 `../../exec-plans/`。history 位于按月份分的子目录，
  路径需要穿越两层；仓库其余月份与 README 已是这种写法。已逐个校验链接目标存在。

### 新增测试（3 条）

- `testResourceCacheKeyIncludesStylesheetDirectory`
- `testResourceCacheMissIsScopedToDirectory`
- `testBitmapAndIconUseImageBudget`

新增辅助 `makeTinyPNGBytePattern`、`firstDataURI`，并让 `makeSidecarFixture`
支持写入子目录。

### 验证

- `MDictReaderTests`：46/46 通过（43 → 46）。
- 8 词典逐字节基线与 6 词典汇总表：保持不变。
- `build`：BUILD SUCCEEDED，无新增 error。
- 遗留 warning 与上轮相同，均为 `file_length` / `type_body_length`。
