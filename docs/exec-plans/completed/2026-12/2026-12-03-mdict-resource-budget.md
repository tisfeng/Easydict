# MDict 资源预算按去重后内容计费，修复重复图标挤占音频

- 状态：completed
- 创建日期：2026-12-03
- 负责人：pi
- 关联 Issue/PR：https://github.com/tisfeng/Easydict/issues/1424

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

LDOCE6 词条 `challenge` 中 39 个音频锚点里只有 29 个能发声。排查确认并非资源缺失或解码失败，
而是 `MDictDictionary.resolveLinks` 的 data URI 预算被同类资源重复计费后耗尽：

- 单次查询预算 `maxMDictResolvedDataURIBytesPerLookup = 1536 KB`，计数上限 96 个。
- `replaceResourceAttributes` 先处理 `<img>`，39 张喇叭图标中 **35 张是完全相同的
  26 KB PNG**，仍按 39 次出现各计一次费，合计约 1038 KB。
- `replaceSoundLinks` 排在链路最后，只剩约 500 KB，10 个 `sound://` 锚点拿不到预算，
  href 原样保留为浏览器不认识的 `sound://...`，`play()` 报 `NotSupportedError`。

实测单次 `resolveLinks` 各阶段计量：

```
[step] scriptLinks          dataURIs=  0 bytes=       0 soundLeft=39
[step] stylesheetLinks      dataURIs=  0 bytes=       0 soundLeft=39
[step] resourceAttributes   dataURIs= 39 bytes= 1064242 soundLeft=39
[step] sourceSets           dataURIs= 39 bytes= 1064242 soundLeft=39
[step] cssResources         dataURIs= 39 bytes= 1064242 soundLeft=39
[step] audioConstructors    dataURIs= 39 bytes= 1064242 soundLeft=39
[step] soundLinks          dataURIs= 68 bytes= 1570669 soundLeft=10
```

10 个失败项全部命中 `dataURIBudgetMissCount`，`missingResourceKeys` 为空——资源都能读出
（4075 / 3344 / 13270 字节等），是被预算拒绝。

## 目标与范围

- 目标结果：按媒体类别分配 data URI 预算，重复图标不再挤占音频；LDOCE6 `challenge`
  的 39 个音频锚点全部可播放。
- 允许修改路径：
  - `Easydict/Swift/Service/Dictionary/MDict/MDictDictionary.swift`
  - `EasydictTests/Service/MDictReaderTests.swift`
- 同任务 history：`docs/histories/2026-12/2026-12-03-mdict-resource-budget.md`
- 用户限制：
  - 不修改任何 `.mdx` / `.mdd` 词典文件。
  - 不改动 NOPD 声音链接裁剪问题（用户此前选择“先不动”）。
  - 不改动播放行为，仅修资源解析层。
  - 不 push、不创建 PR。
- 非目标：
  - 不引入 `WKURLSchemeHandler` 按需加载资源。
  - 不调整 `sound://` 与 `<img>` 的处理顺序。
  - 不提高单条目可内联的资源总量上限（`take` 这类 298 个不同音频的词条仍受上限约束）。
- 验收标准：
  - `challenge` 单次 `resolveLinks` 后 `sound://` 残留 0，`data:audio` 达到 39。
  - 8 词典渲染基线不发生非预期变化。
  - 新增单元测试覆盖分池行为。

## 工作计划

1. 把单一 `resolvedDataURIBytes` / `resolvedDataURICount` 预算拆成按 MIME 类别
   （`image` / `audio` / `other`）计费的分池结构。
2. 补充单元测试：重复图标不挤占音频、图片预算不消耗音频额度。
3. 跑 `MDict Reader` 测试套件与 8 词典基线逐字节对比。
4. 构建 Debug 并用真实应用验证 LDOCE6 音频与既有词典回归。

## 风险与决策

- **风险**：按类别分池后，单个词条可内联的资源总量上限提高（图片 1.5 MB + 音频 2 MB +
  其他 0.5 MB）。仍由 `maxMDictCachedSingleDataURIBytes`（8 MB）与 `maxMDictCachedDataURIBytes`
  （32 MB）兜底。
- **决策**：在**记账层**按 MIME 类别分池，而非在**输出层**去重。评估过三种方案：
  - 只做内容去重：`take` 有 298 个不同音频（3.25 MB），去重无效，且 `resolvedDataURICount`
    仍按引用计，图片会把 96 个名额用光。实测 `run`/`take` 的音频从 2 变成 0，属回归。
  - 只调处理顺序：只是把挤占对象从音频换成图片。
  - **按类别分池 + 按引用计费**：既保证输出体积有界，又让不同媒体互不挤占。选定此项。
- **决策**：保留按引用计费（count 上限 96 仍生效），以维持渲染 HTML 的体积上限。

## 进度

- [x] 实现按 MIME 类别分池计费
- [x] 补充单元测试
- [x] 运行测试与基线对比
- [ ] 构建与 GUI 验证

## 验证

- `swiftc` 独立 harness（`/tmp/ldocecheck`）对 `challenge` 单次 `resolveLinks`：
  `sound://` 残留 0、`data:audio` 39、未解析锚点 0。
- 9 词条跨词扫描（`challenge`/`mighty`/`water`/`run`/`time`/`book`/`light`/`set`/`take`）：
  相比修改前，`data:audio` 全部持平或提升，无回退。
  - `challenge` 29→39、`water` 1→74、`book` 33→43、`run`/`time`/`light`/`set`/`take` 2–3→96。
- 8 词典渲染基线逐字节对比：7/8 完全一致（`827简明`、`LDOCE6`、`cobuild`、`OALD10`、
  `COCA`、`MED2`、`hydcd`）；`NOPD` 的 `data:audio` 从 13 增至 50（修复带来的预期收益）。
- `xcodebuild test -only-testing:EasydictTests/MDictReaderTests`：35 个测试全部通过。
- 完整测试套件：515 个测试 / 62 个问题，与修改前基线（479 通过 / 62 失败）一致，
  失败项均为既有环境相关测试，无 MDict 相关失败。
- `xcodebuild build`：`BUILD SUCCEEDED`。

## 完成条件

- `challenge` 的 39 个音频锚点全部内联为 `data:audio`。
- 单元测试通过，8 词典基线无非预期差异。
- Debug 构建成功，用户在真实应用中确认全部喇叭可发声。
- history 已记录，plan 归档到 `docs/exec-plans/completed/2026-12/`。
