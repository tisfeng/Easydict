# MDict 资源回退与紧凑格式展开的状态作用域修复

<!-- 文件名：2026-12-04-mdict-review-fixes.md -->

- 状态：completed
- 创建日期：2026-12-04
- 负责人：Agent
- 关联 Issue/PR：https://github.com/tisfeng/Easydict/pull/1431

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

PR #1431 的 Codex 自动审查提出三条 finding，均在 `MDictDictionary.swift` 的
资源解析层，且都已核实成立：

1. **P1** `dataURI(for:)` 只调用 `lookupResource`（仅 MDD），未走 `resourceData`
   的 sidecar 回退。图片与音频无法使用 MDX 同目录的旁车文件；由于页面
   `baseURL: nil` 且 CSP 只放行 `data:` / `blob:`，原样保留的相对 URL 必然渲染失败。
   #1424 的回退只铺到了 CSS 与 JS 文本资源。
2. **P2** `inlinedSidecarPaths` 与 `didLoadLocalStylesheet` 是实例级状态，却被用于
   一次 lookup 内的去重。前者从不重置，导致先查带 `<link>` 的记录会永久关闭后续
   记录的 base-name 样式回退；反向顺序则因 `cachedStylesheets` 缓存绕过去重而重复注入。
3. **P2** `lookup()` 先用 `joined(separator: "\n")` 拼接多记录，`resolveLinks` 才展开
   compact 占位符，`pendingPair` 会跨记录边界泄漏，把下一条记录的文本包进上一条的样式。

三条都属于「lookup 级事实存放在实例级状态」或「在错误的层级展开」的作用域错误。

## 目标与范围

- 目标结果：三条 finding 全部修复；同一次 lookup 的状态不跨 lookup 泄漏；非受影响
  路径的渲染输出保持稳定。
- 允许修改路径：
  - `Easydict/Swift/Service/Dictionary/MDict/MDictDictionary.swift`
  - `EasydictTests/Service/MDictReaderTests.swift`
  - 本计划与同任务 history
- 同任务 history：`docs/histories/2026-12/2026-12-04-mdict-review-fixes.md`
- 用户限制：先分析后修复，不 push、不合并 PR；不在本次改动中触碰 NOPD 声音链接裁剪
  与图标视觉统一（已明确搁置）。
- 非目标：
  - 不修改 `.mdx` / `.mdd` 文件。
  - 不重新设计资源预算分池参数。
  - 不处理 Review 线程回复与 resolve。
- 验收标准：
  - `dataURI(for:)` 对 MDD 未命中的资源走 sidecar 回退，且负缓存语义正确。
  - `inlinedSidecarPaths` 的作用域是单次 `resolveLinks`，两次 lookup 互不影响。
  - compact 展开按记录独立进行，样式不跨记录泄漏。
  - `MDictReaderTests` 全绿；完整测试套件与基线一致。
  - 8 词典基线重新采集并解释每处预期变化。

## 工作计划

1. 修复 finding 1：把 `dataURI(for:)` 的数据来源换成 `resourceData(for:)`，并复核
   `missingResourceKeys` 负缓存的判定条件（MDD 与 sidecar 都缺失才标 missing）。
2. 修复 finding 2：`inlinedSidecarPaths` 改为 lookup 级作用域（`resolveLinks` 开始时
   清空），并区分「本次 lookup 已内联 base 样式」与持久缓存状态。
3. 修复 finding 3：让 compact 展开在记录边界内完成，避免 `pendingPair` 跨 `\n` 泄漏；
   评估 `lookup()` / `resolveLinks` 契约是否需要同步调整。
4. 补 3 个针对性单测（每条 finding 一个），扩展现有 suite。
5. 运行 `MDictReaderTests`，再运行完整套件对比基线。
6. 重新采集 8 词典渲染基线（`/tmp/mdict-review-out`），与 PR head 的输出对比并解释差异。
7. 重新构建 Debug 产物验证编译，并按需同步到 `~/Applications/Easydict-debug.app`。

## 风险与决策

- **风险**：finding 1 修复后 sidecar 图片与音频会被内联，词典输出体积可能上升，8 词典
  基线中 NOPD / LDOCE6 可能变化。需要逐条解释，不能只看体积。
- **风险**：finding 2 若改为清空 `inlinedSidecarPaths`，需要确认 base-name 样式回退在
  同一次 lookup 内仍能正确去重（`<link>` 与 base-name 指向同一文件时不重复注入）。
- **风险**：finding 3 触及 `resolveLinks` 的调用契约，单测 harness 直接调用该方法，
  改动需同步调整，否则测试会静默失效。
- **决策**：三条一起修，因为它们共享同一资源解析层，分开改容易互相干扰。
- **决策**：优先最小作用域修正，不重构资源解析整体结构。

## 进度

- [x] 修复 finding 1（sidecar 回退覆盖 dataURI）
- [x] 修复 finding 2（去重状态限定 lookup 作用域）
- [x] 修复 finding 3（compact 展开按记录隔离）
- [x] 补 3 个单测
- [x] 运行 MDictReaderTests 与完整套件
- [x] 重新采集并对比 8 词典基线
- [x] 构建验证

## 验证

- `agent-xcodebuild.sh test -only-testing:EasydictTests/MDictReaderTests`：38/38 通过
  （35 → 38，新增 3 条直接对应三条 finding）。
- `agent-xcodebuild.sh test`：520 tests / 62 issues；基线 515 tests / 62 issues，失败项
  完全一致（既有 OCR 用例），与本次改动无关。
- 8 词典逐字节基线（`827简明`、`LDOCE6`、`NOPD`、`cobuild`、`OALD10`、`COCA`、`MED2`、
  `hydcd`）：修复前后 **8/8 完全一致**。
- 6 词典汇总表（`len`/`link`/`script`/`style`/`dataIMG`/`dataAUD`）：修复前后完全一致。
  补充说明：汇总表与逐字节基线的数字不同（如 NOPD 2961003 vs 2961643），因为汇总表在
  `after` 二进制的早先一轮已包含 PR head 的行为，两者各自前后自比均一致。
- `agent-xcodebuild.sh build`：BUILD SUCCEEDED。唯一告警 `type_body_length` 在基线中已
  存在，本次只增加行数。
- 结论：当前已安装的 8 本词典都没有命中本次修复的目标场景，因此行为零变化是正确的
  预期，正确性由新增单测保证。

## 完成条件

- 三条 finding 均有对应代码修复与测试覆盖。
- `MDictReaderTests` 全绿，完整套件失败项与基线一致。
- 8 词典基线差异逐条解释完毕。
- 构建通过。
- history 已写入，计划归档到 `completed/2026-12/`。
