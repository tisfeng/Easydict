## 2026-12-03 | 任务：展开 MDict Compact/StyleSheet 紧凑格式占位标记

**Links:** [Issue #1423](https://github.com/tisfeng/Easydict/issues/1423) · [计划](../../exec-plans/completed/2026-12/2026-12-03-mdict-compact-stylesheet.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 问题

MDX 2.0 的 `Compact="Yes"` 词典把重复标签替换成 `` `n` `` 占位标记，由 header 的
`StyleSheet` 定义标签对。Easydict 既不解析这两个属性，也不展开标记，于是紧凑格式词典
把占位标记当正文输出：

```
`1`mighty`2``2`
`3`[ˈmaɪti] `4`-2`2``2`
```

`简明英汉必应版` 与 `汉语大辞典Hydcd_v5` 受影响。

### 改动

- `MDictHeaderParser.parseHeader`：解析 `Compact`（回退 `Compat`，默认 `No`）；
  新增 `parseStyleSheet(_:)` 按三行一组解析「编号 / 起始标签 / 结束标签」，
  先统一换行再按 `\n` 切分，**不折叠连续空行**（空行代表空标签）；
  新增 `unescapeXMLAttribute(_:)` 反转义 `&lt;` `&gt;` `&quot;` `&apos;` `&amp;`，
  其中 `&amp;` 最后处理以避免二次解码。
- `MDictReader.MDictHeader`：新增 `isCompact` 与 `styleSheet` 字段，同步 `CodingKeys`、
  `init(from:)`（`decodeIfPresent` 给默认值）与 `encode(to:)`；新增
  `MDictStyleTagPair`（`open` / `close`）。
- `MDictMetadataCache.schemaVersion`：2 → 3。`MDictHeader` 被持久化，不提升版本会读到
  缺字段的旧缓存。
- `MDictDictionary`：新增 `header` 访问器与 `compactPlaceholderRegex`；
  `resolveLinks` 第一步改为 `expandCompactPlaceholders(in:)`。
- `EasydictTests/Service/MDictReaderTests.swift`：新增 8 个用例
  （三元组解析、空标签、非紧凑空表、实体反转义、端到端展开、未知编号保留、空标签展开为空、
  非紧凑词典不展开），并为 fixture 增加 `extraHeaderAttributes` 参数。

### 展开语义

一条记录按标记切分，每段文字被**其前面**的标记标签对包裹，第一个标记之前的文字保持裸露；
样式表里没有的编号原样保留；仅当 `isCompact` 为真、样式表非空且文本含反引号时才处理。
不在末尾倒序补闭合标签，而是逐段就地包裹，避免嵌套错位。

展开放在 `resolveLinks` 最前面，早于 `entry://` 改写与资源内联，这样标记包裹的资源属性
仍能被后续 `src` / `srcset` / `sound:` 流程识别。

### 验证

- 回归基线：8 部词典 `resolveLinks` 输出与改动前逐字节比对，
  `LDOCE6` / `NOPD` / `cobuild` / `OALD10` / `COCA` / `MED2` 全部 IDENTICAL；
  仅 `简明英汉必应版`（223 → 355 B）与 `hydcd`（9214 → 17019 B）变化，符合预期。
- 真实词条：`简明` 5 条、`hydcd` 7 条带标记记录全部展开，残留反引号 0。
- 标签平衡：`hydcd`「一」展开后 `<b>` 23/23、`<font>` 181/181、`<span>` 22/22 全部配对。
- 渲染：`简明英汉必应版` / `mighty` 在 WKWebView 中渲染为大号加粗标题、蓝色音标、
  灰色级别信息，与欧路词典一致；输出 286 B，无残留反引号。
- 单元测试：新增 8 个用例全部通过；全量 513 个测试中 479 通过，
  62 个失败全部是 OCR / AppleScript / 网络翻译相关的既有环境问题，与 MDict 无关。
- 构建：Debug 配置 `BUILD SUCCEEDED`；运行中的进程加载的是同一次构建的
  `Easydict-debug.debug.dylib`。

### 未做

- 未 push、未创建 PR。
- 未实现 `#1424` 补充说明中的 NOPD 音频链接裁剪修复（用户明确暂不处理）。
- 未重打包任何 MDX，未改动用户词典文件。
- 非 HTML 格式词典不做标记展开。
