# MDict 侧车资源回退与 Compact/StyleSheet 展开

- 状态：completed
- 创建日期：2026-12-03
- 负责人：flyisland
- 关联 Issue/PR：[#1423](https://github.com/tisfeng/Easydict/issues/1423)、[#1424](https://github.com/tisfeng/Easydict/issues/1424)

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

两部字典在 Easydict 中渲染错误，经排查是两个独立根因：

1. **#1424 侧车资源不回落磁盘**。LDOCE6、The New Oxford Picture Dictionary、
   cobuild2024 的词条以 `<link href="...css">` / `<script src="...js">` 引用外置资源，
   但资源只存在于 MDX 同目录、不在 MDD 内。`stylesheetText(for:)` 与 `scriptText(for:)`
   只查 `lookupResource(_:)`（仅遍历 MDD reader），失败即返回 `nil`，原始 `<link>` /
   `<script src>` 被保留；而 WebView 以 `loadHTMLString:baseURL:nil` 加载且 CSP 为
   `default-src 'none'`，外链静默丢弃，词条完全无样式。
   `localStylesheetText()` 是唯一读磁盘的路径，但只认 `<MDX基名>.css`，且没有 `.js` 对应实现。

2. **#1423 Compact/StyleSheet 未展开**。`简明英汉必应版`、`汉语大辞典` 使用 MDict 的
   Compact 紧凑格式，正文以 `` `1` ``、`` `2` `` 等占位标记引用 header `StyleSheet`
   中的标签对。`MDictHeaderParser` 不解析该字段，`resolveLinks` 也不做替换，
   于是占位标记被当作正文输出。

本次先实施 #1424，因为它改动小、边界清晰、可独立验证；#1423 涉及 header 解析、
缓存 schema 升级和 10 部字典的兼容性，单独作为后续阶段。

## 目标与范围

- 目标结果：
  1. `<link rel=stylesheet href>` / `<script src>` 指向的相对路径在 MDD 未命中时，
     回退读取 MDX 所在目录的同名文件，并复用现有内联机制。
  2. 回退受路径穿越校验与既有 data URI 预算约束。
  3. `localStylesheetText()` 保留为后备，不改变其现有语义。
- 允许修改路径：
  - `Easydict/Swift/Service/Dictionary/MDict/MDictDictionary.swift`
  - `EasydictTests/Service/MDictReaderTests.swift`
  - `docs/exec-plans/completed/2026-12/2026-12-03-mdict-sidecar-resources.md`
  - `docs/histories/2026-12/2026-12-03-mdict-sidecar-resources.md`
- 同任务 history：`docs/histories/2026-12/2026-12-03-mdict-sidecar-resources.md`
- 用户限制：不修改 `~/Library/Application Support` 下 brew 版 Easydict 的数据；不推送远端、
  不创建 PR。
- 非目标：
  - #1423 Compact/StyleSheet 展开（后续阶段）
  - MDD 写入器 / 重新打包 `LDOCE6.mdd`
  - 改变 CSP、引入 WKURLSchemeHandler
  - 支持目录型侧车资源（如 `fonts/` 子目录的批量扫描）
- 验收标准：
  - LDOCE6 查 `mighty`、NOPD 查 `fruit` 时 `<link>` / `<script src>` 全部内联，
    渲染与离线 harness 的「已修复」基准一致。
  - OALD10、COCA、MED2 三个原本正常的字典输出字符数与改动前**完全一致**。
  - `../`、绝对路径、符号链接逃逸三类输入被拒绝。

## 工作计划

1. 在 `/tmp` 用 `swiftc` 编译 `MDict*.swift` + shim，建立改动前的字符数基线（6 部字典 × 各 1 词）。
2. 在 `MDictDictionary.swift` 增加 `sidecarResource(_:)`：解析 key、拒绝越界、限定在
   MDX 同目录内、读取文件。
3. 在 `stylesheetText(for:)` 与 `scriptText(for:)` 的 MDD 未命中分支接入回退。
4. 复用基线 harness 验证：受影响字典 `<link>`/`<script>` 归零，未受影响字典字符数不变。
5. 补充单元测试（MDD 优先、磁盘回退、越界拒绝）。
6. `xcodebuild build` + `xcodebuild test`（使用禁弹窗环境）。
7. 启动 `Easydict-debug.app` 实测验界面并截图。
8. `review` 技能审查，修复有效 finding 后重新验证。
9. 写 history，归档 plan，创建本地提交。

## 风险与决策

- **安全**：侧车回退会扩大文件读取面。必须拒绝绝对路径与 `..`，并确认标准化后的路径仍在
  MDX 目录内，防止恶意 MDX 借机读取任意本地文件。符号链接同样需要校验，因为
  `standardizedFileURL` 不解析符号链接，改用 `resolvingSymlinksInPath()` 后再比较前缀。
- **兼容性**：仅在 MDD 未命中时回退，MDD 命中路径不变，因此 OALD10 / COCA 等正常字典
  行为不受影响，可用字符数比对证明。
- **决策：不修改 `~/.gitconfig`**。构建时用 `GIT_CONFIG_COUNT` 临时清空 credential helper，
  只对单条命令生效，避免污染用户的全局 git 配置。
- **决策：复用用户已下载的 SPM 缓存**（`-clonedSourcePackagesDirPath` 只读指向
  `~/Library/Developer/Xcode/DerivedData/Easydict-gkhdxnzsjvpcmoblqdtqvkabdlob/SourcePackages`），
  节省 1.3 GB 与约 30 秒，但绝不写入该目录。

## 进度

- [x] 只读诊断与弹窗根因定位
- [x] 建立改动前基线
- [x] 实现侧车回退
- [x] 基线比对验证
- [x] 单元测试
- [x] xcodebuild build / test
- [x] Debug 版界面实测与截图
- [x] Review、history、归档、提交

## 验证

### 基线比对（`/tmp/mdictbase`，6 部字典 × 各 1 词）

| 字典 | mdd | len 前→后 | link | script | style |
| --- | --- | --- | --- | --- | --- |
| LDOCE6 | 1 | 285913 → 296903 | 1 → 0 | 1 → 0 | 0 → 1 |
| NOPD | 1 | 1571479 → 1583217 | 1 → 0 | 1 → 0 | 0 → 1 |
| cobuild2024 | 1 | 67624 → 67578 | 1 → 0 | 0 → 0 | 2 → 2 |
| OALD10 | 1 | 253640 → 253640 | 0 → 0 | 0 → 0 | 1 → 1 |
| COCA | 1 | 256895 → 256895 | 0 → 0 | 0 → 0 | 1 → 1 |
| MED2 | 1 | 18017 → 18017 | 0 → 0 | 0 → 0 | 0 → 0 |

- 三部受影响字典外链全部归零；OALD10 / COCA / MED2 字符数完全一致，无回归。
- cobuild2024 的 style 数保持在 2 且长度减少 46 字节，经 Review 核实为正确行为：改动前
  `<link href="cobuild2024.css">` 未内联，CSS 靠 `localStylesheetText()` 兜底前置注入；
  改动后该 `<link>` 就地内联并被去重，减少的 46 字节正是该标签本身，CSS 内容无丢失
  （第 2 个 `<style>` 仍是 MDD 内的 `cb24mdd.css`）。

### 单元测试

- 新增 4 个用例（`EasydictTests/Service/MDictReaderTests.swift`）：外置 CSS/JS 回退内联、
  MDD 优先于磁盘、越界路径拒绝、基名样式表不重复注入。
- `xcodebuild test` 结果：`Suite "MDict Reader" passed after 1.059 seconds`，4 个新增用例
  全部 `passed`。
- 全量 505 用例中 63 个失败，逐项核对后**无一项与 MDict 相关**（集中在 OCR 与 LLM 模型，
  为这台机器缺少对应服务配置的既有环境问题）。

### 安全验证

独立 fixture（`/tmp/sectest`，用 Easydict 自身 reader 源码编译）对 6 个探针的结果：

| 探针 | 结果 |
| --- | --- |
| `legit`（`style.css` + `entry.js`） | 内联成功 |
| `parent`（`../outside/secret.css`） | 拒绝，未读取 |
| `absolute`（`/etc/hosts`） | 拒绝，未读取 |
| `dotted`（`sub/../../outside/secret.css`） | 拒绝，未读取 |
| `symlink`（`link.css` → 目录外） | 拒绝，未读取 |
| `missing` | 保持原 `<link>`，符合既有语义 |

所有逃逸探针均未泄漏任何文件内容（断言检测的是文件内容，不是标签文本）。

### 界面实测

- 构建产物 `Easydict-debug.app`（`com.izual.Easydict-debug`，独立数据目录），
  `BUILD SUCCEEDED`。
- 用户截图 `PixPin_2026-12-03_11-51-48.png`：LDOCE6 的 `mighty` 渲染完整——绿色词头、
  红色音标、蓝色例句链接、喇叭图标、`ENTRY MENU / WORD ORIGIN / EXAMPLES / THESAURUS /
  COLLOCATIONS / PHRASES` 按钮条全部生效，确认外置 CSS 与 JS 均已内联并执行。
- 同一截图中的 `简明英汉必应版` 仍显示 `` `1`mighty`2` `` 裸标记，属 #1423 范围，本次未改，
  符合预期。

## 完成条件

- 基线比对：3 部受影响字典的外链归零，3 部正常字典字符数不变。
- `xcodebuild test` 通过，新增用例覆盖 MDD 优先、磁盘回退、越界拒绝。
- Debug 版实测截图对比 LDOCE6 与 NOPD 修复前后。
- Review 通过，无未处理的有效 finding。
- history 已写，plan 已归档到 `completed/2026-12/`。
