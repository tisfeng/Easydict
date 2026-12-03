# MDict Compact/StyleSheet 紧凑格式展开

<!-- 文件名：2026-12-03-mdict-compact-stylesheet.md；命名规则见 docs/histories/README.md 的“命名与 slug”。 -->

- 状态：completed
- 创建日期：2026-12-03
- 负责人：flyisland
- 关联 Issue：[#1423](https://github.com/tisfeng/Easydict/issues/1423)

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

MDX 2.0 支持 `Compact="Yes"` 紧凑格式：词条正文用 `` `n` `` 占位标记替换重复标签，
`StyleSheet` 属性以「编号 / 起始标签 / 结束标签」每 3 行一组定义标签对。

Easydict 既不解析 `Compact` / `StyleSheet`，也不做标记展开，因此紧凑格式词典把占位标记
当正文输出。`简明英汉必应版` 查询 `mighty` 显示为：

```
`1`mighty`2``2`
`3`[ˈmaɪti] `4`-2`2``2`
```

而欧路词典 / Mdict 会展开成大号加粗标题、蓝色音标、灰色附加信息。

本机 10 部 MDX 中 `Compact="Yes"` 且 `StyleSheet` 非空的有 2 部：`简明英汉必应版`
（12 行 / 4 个样式）、`汉语大辞典Hydcd_v5`（69 行 / 23 个样式），二者均错乱。

## 目标与范围

- 目标结果：紧凑格式词典的词条按 `StyleSheet` 展开后渲染，排版与欧路词典一致；
  非紧凑词典渲染结果逐字节不变。
- 允许修改路径：
  - `Easydict/Swift/Service/Dictionary/MDict/MDictReader/MDictHeaderParser.swift`
  - `Easydict/Swift/Service/Dictionary/MDict/MDictReader/MDictReader.swift`（仅 `MDictHeader`）
  - `Easydict/Swift/Service/Dictionary/MDict/MDictReader/MDictMetadataCache.swift`（schemaVersion）
  - `Easydict/Swift/Service/Dictionary/MDict/MDictDictionary.swift`
  - `EasydictTests/Service/MDictReaderTests.swift`
  - 本计划的 history
- 同任务 history：`docs/histories/2026-12/2026-12-03-mdict-compact-stylesheet.md`
- 用户限制：
  - 不 push，不创建 PR。
  - 不实现 `#1424` 补充说明中的 NOPD 音频链接裁剪修复（用户词典使用频率低，暂不处理）。
  - 不重打包 MDX，不改动用户词典文件。
- 非目标：
  - MDD 写入能力。
  - `#1424` 的侧车资源回退（已在 `45819439` 完成）。
  - 音频链接 24px 裁剪问题（已记录在 `#1424` 补充说明）。
  - 非 HTML 格式（`Format` 不含 `Html`）词典的标记展开。
- 验收标准：
  - `简明英汉必应版` 查询 `mighty` 展开为 `<b style="font-size:180%;">mighty</b></br></br>...`。
  - 6 部既有词典的 `resolveLinks` 输出与修改前逐字节一致。
  - 新增单测覆盖三元组解析与标记展开，`MDict Reader` 套件全绿。

## 工作计划

1. 解析 header 的 `Compact` / `Compat` 与 `StyleSheet`，注意 XML 实体反转义，
   并保留 StyleSheet 中的空行（空行代表空的起始/结束标签）。
2. `MDictHeader` 增加 `isCompact` 与样式表字段，同步 `CodingKeys` / `init(from:)` / `encode(to:)`，
   并提升 `MDictMetadataCache.schemaVersion`（2 → 3），否则旧缓存会把新字段读成缺省值。
3. 在 `MDictDictionary.resolveLinks` **最前面**（早于 `entry://` 改写与资源内联）展开标记。
4. 补充单测：三元组解析（含空行、空标签）、标记展开（含未知编号、前缀文本、相邻标记）。
5. 构建、跑测试、界面实测、Review、写 history、提交。

## 风险与决策

- **缓存兼容**：`MDictHeader` 是 `Codable` 且被 `MDictMetadataCache` 持久化，新增字段必须
  提升 `schemaVersion`，否则已有缓存缺少新字段，`init(from:)` 解码失败或读成 `nil`。
- **XML 实体**：header 中 `StyleSheet` 的标签是实体转义的（`&lt;b style=&quot;...&quot;&gt;`），
  必须先反转义再作为 HTML 输出，否则词条里会出现字面 `&lt;b&gt;`。
- **空行语义**：`汉语大辞典Hydcd_v5` 的样式表含大量空行，且编号 12 的起始与结束标签都是空串。
  StyleSheet 必须按 `\n` 原样切分，不能用折叠连续换行的方式解析，否则三元组会错位。
  有效的 `` `12` `` 标记展开后等于「删除标记」。
- **与参考实现的差异**：`readmdict.py` 的 `_substitute_stylesheet` 以 `KeyError` 处理未知编号，
  且不检查 `Compact`。本实现只展开样式表中存在的编号、未知编号原样保留，并额外要求
  `Compact`/`Compat` 为 `Yes`，避免对非紧凑词典做无意义改写（保证逐字节不变）。
- **展开位置**：放在 `resolveLinks` 最前面。标记可能包裹资源属性（如 `` `5`<img src="x.png">`6` ``），
  先展开可让后续 `src` / `srcset` / `sound://` 内联流程照常工作。反向顺序则可能因为
  标记文本干扰属性正则而漏改。
- **空白语义**：`readmdict.py` 会把带尾随换行的整段 `rstrip()` 并补 `\r\n`。本实现直接
  替换拼接、不改动换行，保留原始字节，避免在 `<br>` 语义上引入差异。
- **CSP**：展开只引入 `<b>` / `<font>` / `</br>` 等内联标签，不引入外部资源，
  因此不需要调整 `MDictService` 的 Content-Security-Policy。

## 进度

- [x] 解析 `Compact` / `Compat` / `StyleSheet`
- [x] `MDictHeader` 字段与编解码、`schemaVersion` 提升
- [x] `resolveLinks` 标记展开
- [x] 单元测试
- [x] 构建与测试
- [x] 界面验证
- [x] Review
- [x] history 与提交

## 验证

- 构建：`xcodebuild` Debug 配置，命令与签名覆盖见 `docs/agents/build-and-test.md`。
- 单元测试：`EasydictTests/MDictReaderTests`。注意套件名为 `MDict Reader`，
  `-only-testing:EasydictTests/MDictReaderTests()` 会静默执行 0 个测试并报告成功，需核对用例数。
- 回归基线：对 6 部词典在修改前后分别导出 `resolveLinks` 输出并逐字节比对，
  确保非紧凑词典零差异。
- 界面验证：Debug 应用导入 `简明英汉必应版`，查询 `mighty`，与欧路词典对照。

## 完成条件

- 上述验证全部通过，非紧凑词典输出逐字节一致。
- 计划归档到 `docs/exec-plans/completed/2026-12/`。
- history 写入 `docs/histories/2026-12/`。
- 本地提交完成（不 push）。
