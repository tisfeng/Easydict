## 2026-12-05 | 任务：按结果来源调整划词窗口高度

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-05-selection-window-result-growth.md)、[定位设计](../../design-docs/query-window-placement.md)、[Issue #1386](https://github.com/tisfeng/Easydict/issues/1386)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

调整 `fix/selection-window-screen-edge` 上的划词定位，按实际撑高窗口的结果区分普通和流式服务。
更新定位规则，实测屏幕底部短译文、流式两次上移和混合结果，留在当前分支且暂缓提交。
随后确认按每轮最多增加屏幕可见高度的三分之一补足，并要求对三种场景重新实测。
将流式上移收敛到两档，并根据实测把两档调整为可见屏高的 40% 和 80%。

### 变更

- 鼠标定位的未钉住划词窗口按鼠标落点和可见区约束上屏。开窗与自动查询分派均移除了提前预留的判断。
- 整批结果超出底边时按需上移。流式方案先验证半屏、三分之二两档，随后调整为每轮触底最多增加当前屏幕可见高度的三分之一。
- 按当前屏幕可见高度设置两档可用空间，不足时先补到 40%，再补到 80%。多家流式服务共享档位，新的一次查询重置档位。
- 可用空间受屏幕和窗口限高约束，超限可滚动。仅记录实际增高的结果行，合并布局时整批优先。钉住或拖动窗口后保留当前顶边。

### 设计意图

把控制窗口位移的决策放在结果高度已知的阶段。短结果可以靠近选区，持续增长的结果既有空间又能限制上移次数。
服务配置决定单次请求使用的返回方式，同一流的终态仍沿用增量规则。

### 验证

#### 固定两档方案

- `agent-xcodebuild.sh test -only-testing:EasydictTests/ReverseTranslationTests -only-testing:EasydictTests/MarkdownRendererTests`：35 项通过。
- 独立界面验收用 Chrome 底部的公开样本“自定义 Chrome”，通过划词快捷键进入鼠标定位窗口。
  本地 OpenAI 兼容服务返回受控的 JSON 和 SSE，复现多服务返回时序。三组窗口的 X 为 1,122，宽 410。
  以下坐标以屏幕左上角为原点，单位为 pt。
- 短译文 `Customize Chrome`：窗口顶边 Y 从 910 到 850，高度从 207 增至 267，底边保持 1,117。
- 纯流式：可见区高 1,084，底边 Y 为 1,117。顶边 Y 从 910 变为 575，再变为 394，两次分别上移 335 和 181。
  窗口实际高度依次为 207、267、393、723，后续片段到达后顶边保持在 394。滚动可读到样本末行，窗口边界保持稳定。
- 混合返回：首个流式结果将顶边由 873 移到 575。下一批流式和整批响应相差约 4 ms，合并后窗口高 574、
  顶边 Y 为 543，只上移 32。后续单独到达的流式片段触发第二档，顶边到 394。
- 同输入的旧 Debug 开窗即在 Y 为 575 处，后续顶边保持不动。新版首次顶边 Y 为 910，比基线更靠近选区 335。
- 补测留有余量时，首段流式结果将高度从 207 增至 267，顶边保持 Y 为 820。随后手动拖到 Y 为 515，
  后续流式结果将高度增至 602，顶边仍保持在 515。
- 复核了同一请求的流式终态、只记录正向行高变化、合并更新的优先级，以及窗口拖动、钉住和新查询时的状态。
- 验收结束后关闭受控服务和测试窗口，恢复原 Debug 应用及临时偏好。

#### 每轮补三分之一方案

- `agent-xcodebuild.sh test -only-testing:EasydictTests/ReverseTranslationTests -only-testing:EasydictTests/MarkdownRendererTests`：最终构建 35 项通过。
- 复用 Chrome 底部公开样本“自定义 Chrome”、同一鼠标落点和 410 pt 窗宽。Apple 离线翻译返回 `Custom Chrome`，
  窗口顶边 Y 从 910 到 850，实际高度从 207 到 267，底边保持 1,117。窗口侧边与选区约相隔 20 pt。
- 纯流式使用本地受控 SSE。稳定帧的顶边 Y 与实际高度依次为 `910 / 207 → 549 / 267 → 549 / 393 → 188 / 729 → 33 / 1084`。
  屏幕可见区从 Y 33 到 1,117，三次分别上移约 361、361、155 pt。触及上限后，后续片段及滚动均未移动窗口。
- 混合返回使用同一公开样本。首个 SSE 片段让顶边到 Y 512，留出 605 pt。下一次整批和流式响应相差约 4 ms，
  合并后内容高 658 pt，顶边只上移 53 pt。后续独立流式增长继续按三分之一的规则上移。
- 窗口限高设为 70% 时，第二次从 Y 549 移到 358，只补约 191 pt。之后高度最多约 759 pt，顶边保持在 Y 358，余下译文可滚动查看。
- 同样的 SSE 时序在前一轮 Debug 产物上复测，最高为 723 pt。验收后恢复两个 Debug 偏好域与原路径的单实例应用。
- 审查确认当前窗口所在屏决定步长，内容高度先受配置和屏幕限高约束，只有发生流式行增高并且触底的布局轮次可以补足。未发现需修复的问题。

#### 三分之一与三分之二两档

- `agent-xcodebuild.sh test -only-testing:EasydictTests/ReverseTranslationTests -only-testing:EasydictTests/MarkdownRendererTests`：35 项通过。
- 同一 Chrome 底部公开选词的可见区高 1,084 pt、底边 Y 为 1,117。候选纯流式稳定帧的顶边 Y 与实际高度为
  `910 / 207 → 756 / 267 → 394 / 393 → 394 / 723`，两次分别上移 154、362 pt，可用空间约为 361、723 pt。
- 后续流式片段和滚动时顶边保持在 Y 394。相同受控 SSE 时序在上一版为 `910 → 549 → 188 → 33`；候选重选后可再次触发两档。
- 混合返回的稳定帧为 `873 / 244 → 756 / 304 → 459 / 658 → 394 / 723`。中间的整批结果按需上移，随后流式仍能使用第二档。短整批译文只上移 60 pt。
- 审查核对档位共享、配置限高、重置时机和整批优先顺序，未发现需修复的问题。
- 通过 Xcode 的 **Product > Stop** 停止原调试会话。验收结束后关闭测试实例并恢复临时偏好，原 Debug 应用留给用户在 Xcode 中运行。

#### 40% 与 80% 两档

- `agent-xcodebuild.sh test -only-testing:EasydictTests/ReverseTranslationTests -only-testing:EasydictTests/MarkdownRendererTests`：35 项通过。
- 单屏可见高 1,084 pt，使用同一 Chrome 底部公开样本和受控 SSE。稳定帧 `Y / H` 从 `910 / 207` 到 `683 / 267`，
  再到 `250 / 729`，最后为 `250 / 867`。两档可用空间分别约 434、867 pt，后续结果继续增长时顶边保持在 Y 250。
- 初始已有 575 pt 可用空间时，结果先在原位置增长，触底后直接补到 80%，顶边由 Y 542 移至 Y 250，最终高度 867 pt。
- 配置限高为 50% 时，窗口仍先补到 40%，第二次受限停在 542 pt，后续片段保持顶边。测试实例退出后恢复临时偏好，原 Debug 应用留给用户在 Xcode 中运行。
- 审查确认两档共用同一个比例基准，并沿用窗口限高、整批优先和重置规则。

### 受影响文件

- `Easydict/Swift/Service/Model/QueryService.swift`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.h`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryWindow.h`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryWindow.m`
- `Easydict/objc/ViewController/Window/WindowManager/EZWindowManager.m`
- `docs/design-docs/query-window-placement.md` 与同任务执行计划。

### 后续事项

- 界面验收使用单屏及划词快捷键。Chrome 浮标入口、图钉与多屏未覆盖。
