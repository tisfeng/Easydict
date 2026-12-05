## 2026-12-03 | 任务：按媒体类别分池 MDict 资源预算，修复 LDOCE6 音频被挤占

**Links:** [#1424](https://github.com/tisfeng/Easydict/issues/1424) · [计划](../../exec-plans/completed/2026-12/2026-12-03-mdict-resource-budget.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

LDOCE6 词条 `challenge` 中，点击两个音标喇叭和两个例句喇叭时只有最后一个能发声。
要求排查并修复。

### 变更

- `MDictDictionary.swift`：把单一 data URI 预算拆成按 MIME 类别（`image` / `audio` /
  `other`）的独立池，各自持有自己的计数与字节额度。
- `MDictDictionary.swift`：新增 `dataURIBudgetKind(for:)` 与 `dataURIBudgetLimit(for:)`，
  `reserveDataURIBudget(bytes:mimeType:)` 按类别记账。
- `MDictReaderTests.swift`：新增 2 个单元测试，覆盖“重复图标不挤占音频”与
  “图片额度不消耗音频额度”。
- `MDictEntryScript.js`：`playAudio()` 增加 `[mdict-audio]` 诊断日志（纯新增，不改播放行为）。

### 设计意图

真正的瓶颈不是播放器、编码或音量，而是资源解析管线里的预算分配。`resolveLinks` 的处理顺序是
先 `<img>` 后 `sound://`，而两者共用同一个 1536 KB 的字节池：

- LDOCE6 的 39 个音频锚点各自内联同一张 26 KB 喇叭图标，按引用计费合计约 1038 KB。
- 轮到 `replaceSoundLinks` 时预算已耗尽，10 个锚点的 href 仍保留为浏览器不认识的
  `sound://...`，`play()` 报 `NotSupportedError` —— 表现为“点了没声音”。

选择按 MIME 类别分池，而不是只做内容去重，理由是可测的：`take` 有 298 个**不同**的音频
（3.25 MB），去重完全无效；而且去重后 `resolvedDataURICount` 仍按引用计，图片会先把 96 个
名额用光。实测只做去重时 `run` 与 `take` 的 `data:audio` 从 2 变成 0，属于回归。分池 + 按引用
计费同时满足两个约束：不同媒体互不挤占，渲染体积仍然有界。

保留按引用计费也意味着单条目能内联的资源总量上限确实提高了，但这是修复的必要代价，
并由 `maxMDictCachedSingleDataURIBytes`（8 MB）与 `maxMDictCachedDataURIBytes`（32 MB）兜底。

### 验证

- 独立 `swiftc` harness（`/tmp/ldocecheck`）对 `challenge` 单次 `resolveLinks`：
  `sound://` 残留 0、`data:audio` 39、未解析锚点 0。
- 9 词条跨词扫描，`data:audio` 全部持平或提升，无回退：
  `challenge` 29→39、`water` 1→74、`book` 33→43、`run`/`time`/`light`/`set`/`take` 2–3→96。
- 8 词典渲染基线逐字节对比：7/8 完全一致；`NOPD` 的 `data:audio` 从 13 增至 50（预期收益）。
- `xcodebuild test -only-testing:EasydictTests/MDictReaderTests`：35 个测试全部通过。
- 完整测试套件：515 个测试 / 62 个问题，与修改前基线（479 通过 / 62 失败）一致，
  失败项均为既有环境相关测试。
- 手动检查：`xcodebuild build` 返回 `BUILD SUCCEEDED`，Debug 应用已重启供用户验证。

### 受影响文件

- `Easydict/Swift/Service/Dictionary/MDict/MDictDictionary.swift`
- `Easydict/Swift/Service/Dictionary/MDict/MDictEntryScript.js`
- `EasydictTests/Service/MDictReaderTests.swift`

### 后续事项

- `take`、`run` 等词条仍有 200–490 个音频锚点未能内联，因为其音频总量（2.5–3.5 MB）
  本身超出单次查询上限。要根治需要 `WKURLSchemeHandler` 按需加载，不在本次范围。
- 测试 fixture 的 `makeTemporaryMDD` 只能使用不含 `/` 或 `\` 的资源键（分隔符会被
  MDictReader 当作层级路径处理）。这是既有 fixture 的限制，本次通过改写测试资源名绕开。
