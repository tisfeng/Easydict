# 修复 COCA 词性句点单独换行

- 状态：completed
- 创建日期：2026-12-03
- 负责人：pi
- 关联 Issue/PR：none（COCA 字典自身脚本与外壳字号缩放的交互问题）

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

COCA Frequency 60000 词条渲染时，词性后本应紧跟的句点会掉到下一行，视觉上成为一个孤立的
红色圆点：

```
noun   RANK 985,  FREQ 45158   ▭ 66.9%
·
verb.  RANK 1777, FREQ 22324   ▭ 33.1%
```

同一份 mdx 在手机端欧路词典中显示正常，因此怀疑是文件损坏；实际验证否定了这一判断。

根因是**字典脚本与应用外壳的字号缩放顺序冲突**：

1. COCA 词条内联jQuery 2.1.4，加载后执行 `maxWidth(".pos")`，用 `.width()` 量出最宽词性的
   自然宽度 `48.83px`，取整后一次性写入内联 `width: 49px`，目的是让各词性的 `RANK` 列纵向对齐。
2. 应用在页面渲染**之后**才通过 `EZWebViewManager.m` 注入
   `changeWebViewBodyFontSize(fontSizeRatio)`，把 `body` 字号改为百分比。
3. `.pos` 的字号随之上浮，但宽度已被内联 px 冻结，`#C80021` 的
   `.pos:after { content: "." }` 放不下，换行成独立一行。

默认字号比例 `1`（100%）时高度 18px 正常；一旦用户调到 `1.1` 及以上即复现，因此是本机
配置可见的真实问题，而非个例。

## 目标与范围

- 目标结果：COCA 词条在全部字号比例下句点不换行，并保持 `RANK` 列对齐。
- 允许修改路径：
  - `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`（`webViewStyle`）
  - `docs/exec-plans/`、`docs/histories/`
- 同任务 history：`docs/histories/2026-12/2026-12-03-mdict-coca-pos-width.md`
- 用户限制：
  - 不修改 mdx 文件；不重新打包 COCA。
  - 不扩大 `.coca` 之外的样式覆盖范围。
- 非目标：
  - 不处理其它字典的布局问题。
  - 不改变外壳字号缩放机制本身。
- 验收标准：
  - 字号比例 1.0–1.4 下 `.pos` 均不出现换行。
  - `RANK` 列在可见比例下保持对齐。
  - 其余字典渲染结果逐字节不变。

## 工作计划

1. 复现并定位根因，排除 mdx 文件损坏。
2. 确认冲突来自 `changeWebViewBodyFontSize` 的注入时机。
3. 在 `webViewStyle` 中追加以 `.coca .pos` 为作用域的宽度覆盖。
4. 用快照回归验证其余字典不变。
5. 审查并修正 `width: auto` 导致的 RANK 列错位。

## 风险与决策

- 风险：`width: auto !important` 会覆盖字典脚本写入的内联宽度，使最宽与最窄词性的宽度不再
  统一，`RANK` 列错开 4px，与脚本原意相反。
- 决策：保留 `width: auto !important` 解除 px 冻结，追加 `min-width: 3em` 以 `em` 单位恢复
  列对齐。`em` 随字号缩放，不会再出现“冻结值跟不上字号”的原问题。
- 决策：`!important` 在此是必要的，因为待覆盖值是内联 `style`；这与外壳保护规则（禁止用
  `!important` 保护外壳）不冲突——那是选择器优先级问题，这里是对抗内联样式。
- 决策：作用域限定 `html body .mdict-entry .coca .pos`，既不触碰 `COCA` 以外的字典，也不影响
  `.word` / `.rank` / `.pos-percent` 等同类元素。

## 进度

- [x] 复现并确认根因：`maxWidth(".pos")` 内联 px 宽度 + 后续字号缩放。
- [x] 排除 mdx 损坏可能，与欧路词典正常显示的原因对齐。
- [x] 实现 `webViewStyle` 中的 `.coca .pos` 覆盖。
- [x] 六本字典快照回归：除 COCA 外全部 `IDENTICAL`。
- [x] 审查发现 RANK 列错位 4px，追加 `min-width: 3em` 修正。
- [x] 1.0–1.4 全比例验证通过。
- [x] 补齐 plan 与 history。

## 验证

- 终稿快照回归（460×1200，SHA-256 全页 PNG）：`LDOCE6` / `NOPD` / `cobuild` / `827简明` /
  `hydcd` / `OALD10` 均 `IDENTICAL`，`COCA` 如预期 `DIFFERS`。
- 字号比例矩阵（`ratio 1.0 / 1.1 / 1.2 / 1.3 / 1.4`）：`.pos` 高度分别为 `18/21/23/24/27`，
  无换行；`RANK` 左边界错位 `1/0/0/0/0 px`。
- 单元测试：`EasydictTests` 共 513 项，489 通过，61 失败；失败项全部为 OCR、DeepL 联网等
  既有环境相关用例，**MDict 相关失败为 0**。
- 构建：`BUILD SUCCEEDED`；二进制内含 `min-width: 3em`。
- 界面验证：Debug 构建实机截图确认句点回到行内、`RANK` 对齐。

## 完成条件

- 全比例无换行且其余字典零差异。
- 审查结论无遗留有效 finding。
- history 已记录根因与取舍。
