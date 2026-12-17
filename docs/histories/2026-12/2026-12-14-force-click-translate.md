## 2026-12-14 | 任务：新增触控板重按翻译

- **Links:** None
- **Context:** `Claude Code / Claude Opus 5.5 + Sonnet 5.5 / macOS 27.2.1 / Xcode 27.2`

### 目标

在任意应用里拖选文字后不松手、继续用力按压触控板时，震动提示并立即弹出划词翻译浮窗，作为默认关闭的「重按翻译」开关。

### 关键决策与变更

- **公开 API 收不到其他应用的重按**：后台进程的 NSEvent 全局 `.pressure` 监听、session 层与 HID 层 CGEventTap（全部事件类型）在真实重按时都收到 0 个压力事件（type 34）。因此改为 `dlopen` 私有 MultitouchSupport，按帧读取原始压力；任一符号缺失时功能静默失效。
- **自己判定重按，而不是依赖系统 stage 2**：拖动持续一段时间后，系统不再识别第二档按压（无震动），原始压力仍然可读。`ForceClickMonitor` 用一把锁保护 `idle → pressing → selecting → fired` 状态机：拖离按下点 8pt 进入 selecting，压力 ≥ 450 触发一次；不拖动的原地重按不触发，避免与系统「查询」手势和空选区冲突。
- **按下即翻译**：触发时回到主线程，先确认焦点是可选文本元素（排除拖文件、拖窗口），更新 `lastPoint` 后复用 `selectTextTranslate` 的流程（抽出 `selectTextTranslateIgnoringEmptyText:`，空选区不开窗）；抬手时只吞掉本次的查询图标。
- **震动只能用私有接口**：`NSHapticFeedbackManager` 在后台应用中不震；`MTActuatorActuate` 可用，有效 actuation ID 为 1–6、15、16，用户实测选定 ID 6、参数 `(0, 0.0, 0.0)`。

### 验证

- 压力实测（MacBook Pro Mac17,9 内建触控板）：

  | 场景 | 压力峰值 |
  | --- | --- |
  | 手指静置 | 20–60 |
  | 普通点击 | 129–270 |
  | 拖选中重按 | 992–1384 |

- 一次性探针中 6/6 次拖选重按被识别，抬手后 AX 读取选区 6/6 正确；最终构建由用户实测按下即弹出译文。
- `agent-xcodebuild.sh build-for-testing` 零项目警告，`agent-preflight.py` 通过；独立 review 无 P0/P1，P2 中的多屏 `lastPoint` 与非文本拖动误触发已修复。

### 后续

- 外接 Magic Trackpad 时震动固定打在第一个可打开 actuator 的设备上，应按回调的 `device` 选择 actuator。
- 设备列表只在开启和唤醒时建立，运行中接入的触控板需重新开关功能才生效。
- 未验证：Magic Mouse 的同偏移值是否会越过阈值；按住鼠标时 AX 取词失败、退回模拟复制的应用（如 Pages）的时序。
