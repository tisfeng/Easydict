## 2026-12-03 | 任务：MDict 词条外置 CSS/JS 回退读取 MDX 同目录

**Links:** [#1424](https://github.com/tisfeng/Easydict/issues/1424)、
[计划](../../exec-plans/completed/2026-12/2026-12-03-mdict-sidecar-resources.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

用户报告 `LDOCE6.mdx` 在 Easydict 中完全无样式，而欧路词典显示正常，要求排查并修复；
已先行提交 issue #1424 记录根因，随后要求实现修复。`简明英汉必应版` 的 Compact 格式错乱
已在 issue #1423 单独记录，本次明确不在范围内。

### 变更

- `MDictDictionary.swift`：新增 `resourceData(for:)`，先查 MDD，未命中时回退
  `sidecarResource(for:)` 读取 MDX 同目录文件；新增 `inlinedSidecarPaths` 记录已内联的
  侧车路径，避免 `localStylesheetText()` 按基名重复注入同一份 CSS。
  `stylesheetText(for:)` 与 `scriptText(for:)` 改用 `resourceData(for:)`。
- `MDictReaderTests.swift`：新增 4 个用例——外置 CSS/JS 回退内联、MDD 优先于磁盘、
  越界路径拒绝、基名样式表不重复注入；新增 `makeSidecarFixture` 与
  `makeTemporaryMDD` 两个测试夹具构造器。

### 设计意图

`stylesheetText(for:)` 与 `scriptText(for:)` 原先只经 `lookupResource(_:)` 遍历 MDD
reader，失败即返回 `nil`，于是 `<link>` / `<script src>` 原样留在 HTML 中；而 WebView 以
`loadHTMLString:baseURL:nil` 加载且 CSP 为 `default-src 'none'`，外链被静默丢弃。

修复选择在资源解析层回退，而不是改动 CSP 或引入 `WKURLSchemeHandler`：
已经有一条把 CSS/JS 内联进 HTML 的成熟通路（`localStylesheetText()`），
复用它不需要放宽 CSP，也不必新增 scheme 处理逻辑。

保留的边界：

- **MDD 优先**。只有 MDD 未命中才读磁盘，因此 OALD10 / COCA / MED2 这类资源在 MDD 内的
  字典输出完全不变（字符数逐一比对证明）。
- **读取范围限定在 MDX 同目录**。拒绝空路径与绝对路径；对候选路径与目录同时
  `resolvingSymlinksInPath()` 后比较前缀，使 `../`、`sub/../../`、指向外部的符号链接
  全部被拒。用 `resolvingSymlinksInPath()` 而非 `standardizedFileURL` 是关键——
  后者不解析符号链接，会放过 symlink 逃逸。
- **不改变内存预算**。单文件大小复用既有 `maxMDictCachedSingleDataURIBytes`（8 MB），
  回退结果走既有 CSS/data URI 缓存与每词条预算，不引入新的无界增长。
- **`localStylesheetText()` 语义不变**。它仍是 `<MDX基名>.css` 的兜底；新增的只是
  「若该文件已通过 `<link>` 内联过则跳过」的去重判断。

### 验证

- 基线 harness（`/tmp/mdictbase`，用仓库自身 reader 源码 + `swiftc` 编译，
  6 部真实字典各查 1 词）：
  - LDOCE6 `mighty`：`link` 1→0、`script` 1→0、长度 285913→296903。
  - NOPD `fruit`：`link` 1→0、`script` 1→0、长度 1571479→1583217。
  - cobuild2024 `mighty`：`link` 1→0、长度 67624→67578。
  - OALD10 / COCA / MED2：长度、`link`、`script`、`style` 计数全部逐字节一致。
- 安全 fixture（`/tmp/sectest`，手工构造 MDX 2.0 + 侧车文件）：`../`、绝对路径、
  `sub/../../`、符号链接四种逃逸探针全部未读出目录外内容；正常相对路径内联成功。
- `xcodebuild build -configuration Debug`：`BUILD SUCCEEDED`。
- `xcodebuild test`：`Suite "MDict Reader" passed after 1.059 seconds`，4 个新增用例
  全部通过。全量 505 用例中 63 个失败，逐项核对无一项与 MDict 相关（集中在 OCR 与 LLM
  模型，属本机缺少对应服务配置的既有环境问题），未修复也未计入本任务结论。
- 界面实测：`Easydict-debug.app`（`com.izual.Easydict-debug`，独立数据目录）中查
  `mighty`，LDOCE6 渲染出绿色词头、红色音标、蓝色例句链接、喇叭图标与
  `ENTRY MENU / WORD ORIGIN / EXAMPLES / THESAURUS / COLLOCATIONS / PHRASES`
  按钮条，确认外置 CSS 与 JS 均已内联并执行。同一截图内 `简明英汉必应版` 仍显示
  `` `1`mighty`2` `` 裸标记，属 #1423 范围，本次未改。

### 待决事项

- #1423 Compact/StyleSheet 展开未实施。需要解析 header 的 `Compact` / `StyleSheet` 字段、
  在 `resolveLinks` 中替换 `` `\d+` `` 占位标记，并升级 `MDictMetadataCache.schemaVersion`
  使旧缓存失效；影响面覆盖 10 部字典，单独作为后续阶段。
- Debug 构建需要 `CODE_SIGNING_ALLOWED=NO`（或本地 `Easydict-debug.local.xcconfig`）。
  工程内 `Easydict-debug.local.xcconfig` 钩子对 target 级配置不生效，因为 target 的
  base configuration 是 Pods 的 xcconfig，没有 include 它。
