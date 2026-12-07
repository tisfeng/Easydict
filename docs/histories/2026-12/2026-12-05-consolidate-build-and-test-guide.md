## 2026-12-05 | 任务：梳理构建与测试指南边界并拆分章节结构

**Links:** [构建与测试](../../agents/build-and-test.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按 Antigravity 与 Codex 交叉评审达成统一的 8 项清单全面整理 `docs/agents/build-and-test.md`。

### 变更

- 在 `docs/agents/build-and-test.md` 第 17 行与第 24 行修正编译检查覆盖措辞（要求包含当前源码与受影响配置的构建）并将 JSON 校验命令更新为 `jq -es 'length == 1' <file> >/dev/null`。
- 在第 28 行衔接外部 PR 隔离边界（链接至 `maintainer-inbox/SKILL.md#验收与合并`），并明确修改已有服务缺少覆盖用例时先核查现有真实用例并执行构建与已授权实测、再按授权规则征求扩写授权的推进顺序。
- 将 `## 界面验证与截图` 按职责拆分为 `### 应用实例与调试会话` 与 `### 实测、截图与证据交付`：分离 CLI 冲突测试与 UI 验收的产物启动边界；明确停止前记录原工作区路径、独立旧实例不重启、恢复前复核原工作区/活动 scheme/运行目标与用户是否已接手；明确以 Xcode 附加到新 PID 为恢复判据，处理跨 worktree `Format` 副作用，并区分未发起、启动失败与已启动未确认附加三种汇报状态。
- 将 `## 测试与工程文件约定` 中的测试授权边界与入库准入原则拆为两条独立条款。

### 设计意图

消除连续迭代引入的规则盲区与长段堆叠，确保 CLI 测试不误拉起应用、跨 worktree 恢复不误改原工作区且能区分恢复状态、外部 PR 不误用本机凭据，同时保持既有命令块与历史入站锚点完整。

### 验证

- `git diff --check` 与 `git diff --cached --check`：通过（无输出，退出码 `0`）。
- `git status --short`、全部出站相对链接与 4 处入站锚点（`#测试与验证原则`、`#选择验证`、`#应用实例与界面验证`、`#界面验证与截图`）核对：通过。
- 命令块比对：两处代码块与 `7ac9d2ccb` 逐字一致。
- 未运行：Xcode 构建、单元测试与实机 UI 验收（纯文档修改）。

### 受影响文件

- `docs/agents/build-and-test.md`
- `docs/histories/2026-12/2026-12-05-consolidate-build-and-test-guide.md`

### 后续事项

- None
