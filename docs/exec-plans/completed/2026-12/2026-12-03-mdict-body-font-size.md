# 对齐 MDict 正文字号与应用结果视图

- 状态：completed
- 创建日期：2026-12-03
- 负责人：pi
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

## 背景

用户反馈 MDict 词条渲染字体偏大，单词尤其明显。排查确认不是 `62255604` 引入的回归：实测
`9a40d9d2`（外壳隔离之前）与当前版本，`html` / `body` / `.mdict-entry` 计算字号完全一致。

真实原因是外壳基准值与应用正文不一致：

| 位置 | 计算 | 实际字号 |
| --- | --- | --- |
| 应用其他 Service 正文 | `14 × 1.1` | **15.4pt** |
| MDict 正文 | `16 × 1.1` | **17.6px** |

`MDictService.webViewStyle` 的 `html:root, html body { font-size: 16px }` 本是用来挡住 OALD10
`html { font-size: 16px; line-height: 1.4 }` 泄漏的复位值，取值 16px 直接沿用了字典侧的常见
基准，于是整体比应用自己的正文大 14%。

单词放大更明显，是因为各字典的单词字号都是相对声明，会乘在这个基准上：
简明 `<b style="font-size:180%">`、OALD10 `h1.headword { font-size: 2.125rem }`、
COCA 继承 body。基准每多 1px，单词被放大 1.8–2.125 倍。

## 目标与范围

- 目标结果：MDict 正文字号与应用其他结果视图一致，单词同步回落。
- 允许修改路径：
  - `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`
  - `docs/exec-plans/`、`docs/histories/`
- 同任务 history：`docs/histories/2026-12/2026-12-03-mdict-body-font-size.md`
- 用户限制：不修改任何 mdx 文件。
- 非目标：
  - 不改变 `EZWebViewManager` 的字号比例机制。
  - 不修正字典自身写死 px 的单词字号（如 hydcd 固定 `18px`）。
- 验收标准：
  - 正文计算字号为 15.4px（= 14 × 1.1），与其它 Service 一致。
  - 各字典单词字号同步回落，比例关系不变。
  - 音频图标尺寸不受影响。

## 工作计划

1. 对比改动前后计算字号，排除既有修复引入回归。
2. 定位基准值来源与单词放大机制。
3. 将外壳基准由 16px 改为 14px。
4. 验证正文、单词、图标尺寸及其余字典行为。
5. 记录并提交。

## 风险与决策

- 风险：`rem` 基准随根元素变化，OALD10 的 `2.125rem` 单词会从 34px 降到 29.75px。实测这是
  正确结果——原值本就参与不了字号调节（`rem` 认根元素，而 `changeWebViewBodyFontSize` 只改
  `body`），改动后反而能跟随。
- 决策：只改基准值，不改任何字典侧选择器。单词字号全部是相对单位，改基准即可整体等比回落，
  无需逐个字典覆盖。
- 决策：`html body .mdict-entry [class*="sound"/"audio"/"speaker" i] { font-size: 16px }` 保持
  不变。它是固定 px，不被基准影响，图标仍是 24×24，无需为此次改动调整。

## 进度

- [x] 排除 `62255604` 为回归来源（改动前后计算值一致）。
- [x] 定位根因：外壳基准 16px vs 应用正文 14pt。
- [x] 基准改为 14px 并补充说明注释。
- [x] 验证正文、单词、音频图标尺寸。
- [x] 补齐 plan 与 history。

## 验证

- 计算字号对比（沿用 `fontSizeRatio = 1.1`）：

  | 字典 | 正文 16px | 正文 14px | 单词 16px | 单词 14px |
  | --- | --- | --- | --- | --- |
  | 827简明 | 17.6px | **15.4px** | 31.68px | **27.72px** |
  | OALD10 | 17.6px | **15.4px** | 34px | **29.75px** |
  | COCA | 17.6px | **15.4px** | 19.36px | **16.94px** |
  | LDOCE6 | 17.6px | **15.4px** | 17.6px | **15.4px** |
  | cobuild | 17.6px | **15.4px** | 17.6px | **15.4px** |
  | NOPD | 17.6px | **15.4px** | — | — |

- 词条高度相应回落（如 OALD10 `1390 → 1111`、NOPD `2731 → 2489`、cobuild `934 → 818`），
  7 部字典快照均 `DIFFERS`，属预期。
- 音频图标：OALD10 / LDOCE6 / NOPD 的 `a[href^=sound|audio]` 盒模型改动前后均为 **24×24**，
  固定 px 规则未受基准影响。
- `xcodebuild build`（Debug，`CODE_SIGNING_ALLOWED=NO`）：**BUILD SUCCEEDED**；反查
  `Easydict-debug.debug.dylib` 含 `font-size: 14px` 1 处。Debug 实例已重启（PID 39866）。
- 未做应用窗口级截图：`screencapture` 受 Screen Recording TCC 限制；界面验收基于等价
  WKWebView 快照。

## 完成条件

- 正文与其它 Service 字号一致。
- 单词等比回落，比例关系不变。
- 图标尺寸零变化。
- history 已记录根因与取舍。
