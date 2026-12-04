## 2026-12-04 | 任务：修复 PR #1431 的 Codex 审查发现

<!-- 文件名：2026-12-04-mdict-review-fixes.md -->

**Links:** [PR #1431](https://github.com/tisfeng/Easydict/pull/1431)、[计划](../exec-plans/completed/2026-12/2026-12-04-mdict-review-fixes.md)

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
