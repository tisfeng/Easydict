## 2026-12-03 | 任务：对齐 MDict 正文字号与应用结果视图

**Links:** [plan](../../exec-plans/completed/2026-12/2026-12-03-mdict-body-font-size.md)

### 执行上下文

- **Agent Name:** `pi`
- **Model:** `deepseek-v4.1-flash-1017`
- **Environment:** `macOS 26.7.3 / Xcode 27.2 (27B52)`

### 用户请求

反馈 MDict 字典渲染字体偏大，单词尤其明显，要求先查原因。确认方向后按建议把外壳基准字号
由 16px 改为 14px。

### 根因

不是 `62255604` 引入的回归。实测 `9a40d9d2`（外壳隔离之前）与当前版本，`html` / `body` /
`.mdict-entry` 的计算字号完全一致，都是 `17.6px`。

真实原因是外壳基准与应用正文不一致：

| 位置 | 计算 | 实际字号 |
| --- | --- | --- |
| 应用其他 Service 正文 | `14 × 1.1` | **15.4pt** |
| MDict 正文 | `16 × 1.1` | **17.6px** |

`webViewStyle` 的 `html:root, html body { font-size: 16px }` 是为了挡住 OALD10
`html { font-size: 16px; line-height: 1.4 }` 泄漏而加的复位值，取值沿用了字典侧常见的 16px
基准，于是整体比应用自己的正文大 14%。应用其余结果视图正文是 `14 * fontSizeRatio`。

单词放大更明显，是因为各字典的单词字号都是相对声明，会乘在这个基准上：
简明 `<b style="font-size:180%">`、OALD10 `h1.headword { font-size: 2.125rem }`、COCA 继承
body。基准每多 1px，单词被放大 1.8–2.125 倍，所以单词的放大主观感受最强。

### 变更

`MDictService.webViewStyle`：`html:root, html body` 的 `font-size` 由 `16px` 改为 `14px`，
并补注释说明取值依据与 `rem` 的连带影响。

### 设计意图

- 只改基准值，不改任何字典侧选择器。单词字号全部是相对单位，改基准即可整体等比回落，不必
  逐字典覆盖，也不会破坏各字典自己的字号层次。
- 选 14px 而不是别的值：应用其他结果视图正文字号就是 `14 * fontSizeRatio`，两者对齐后 MDict
  不再比同屏其它 Service 显胖。
- `rem` 的连带效应是正向的。OALD10 的 `2.125rem` 原先固定 34px、完全不响应字号设置，因为
  `rem` 认的是根元素而 `changeWebViewBodyFontSize` 只改 `body`；基准由 `html:root` 承载后，
  它变成 29.75px 并开始跟随比例，顺带修掉了一个「单词不响应字号调节」的既有缺陷。
- 未改动 `[class*="sound"/"audio"/"speaker" i] { font-size: 16px }`：它是固定 px，不继承基准，
  实测动画图标盒模型在改动前后都是 24×24，无需调整。

### 验证

- 计算字号（`fontSizeRatio = 1.1`）：

  | 字典 | 正文 16px → 14px | 单词 16px → 14px |
  | --- | --- | --- |
  | 827简明 | 17.6 → **15.4** | 31.68 → **27.72** |
  | OALD10 | 17.6 → **15.4** | 34 → **29.75** |
  | COCA | 17.6 → **15.4** | 19.36 → **16.94** |
  | LDOCE6 | 17.6 → **15.4** | 17.6 → **15.4** |
  | cobuild | 17.6 → **15.4** | 17.6 → **15.4** |
  | NOPD | 17.6 → **15.4** | — |

- 词条高度相应回落：OALD10 `1390 → 1111`、NOPD `2731 → 2489`、cobuild `934 → 818`、
  827简明 `264 → 229`、COCA `81 → 72`、LDOCE6 `443 → 409`、hydcd `5341 → 4199`。
  7 部字典快照全部 `DIFFERS`，符合预期。
- 音频图标回归：OALD10 / LDOCE6 / NOPD 的音频链接盒模型改动前后均为 **24×24**，未受基准影响。
- `xcodebuild build`（Debug，`CODE_SIGNING_ALLOWED=NO`）：**BUILD SUCCEEDED**；反查 binary
  含 `font-size: 14px` 1 处。Debug 实例已重启（PID 39866）。
- 未做应用窗口级截图：`screencapture` 受 Screen Recording TCC 限制，`easydict://` 由 Release
  版注册；界面验收基于等价 WKWebView 快照（简明 / OALD10 / COCA 三张）。

### 受影响文件

- `Easydict/Swift/Service/Dictionary/MDict/MDictService.swift`
- `docs/exec-plans/completed/2026-12/2026-12-03-mdict-body-font-size.md`
- `docs/histories/2026-12/2026-12-03-mdict-body-font-size.md`

### 后续事项

- hydcd 的单词字号是字典写死的 `18px`（不随基准变化），属于字典自身问题，本次未处理。
- 用户可自行用 `Cmd +/-` 在 1.0–1.4 之间调节；14px 基准下四档正文分别为
  `14 / 15.4 / 16.8 / 18.2 / 19.6px`。
