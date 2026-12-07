## 2026-12-05 | 任务：完善构建与测试指南的实例边界与校验规则

**Links:** [构建与测试](../../agents/build-and-test.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按 Antigravity 与 Codex 相互审查达成统一的清单更新 `docs/agents/build-and-test.md`（包含 3 项可选顺手项），并在当前分支 `dev` 完成改动。

### 变更

- 补全 `docs/agents/build-and-test.md` 第 24 行的空白与冲突标记检查范围（覆盖未暂存、已暂存、提交端点及未跟踪文件），并补充 Python 脚本无落盘语法检查要求。
- 将第 26 行标题 `## 翻译服务验证示例` 调整为 `## 翻译服务验证`，避免强约束规则被误读为可选示例。
- 重构「界面验证与截图」一节：补充测试宿主共享资源隔离/串行边界；恢复旧 Debug 实例停止前的「无需询问」与排除范围（正式版 `com.izual.Easydict`、Xcode 本体及无关进程）；区分普通退出与 Xcode 调试会话 PID 核对后执行 **Product > Stop**；明确从构建日志 `DerivedData:` 定位 `Build/Products/Debug/Easydict-debug.app`；规定无启动副作用的进程查询、构建后复核工作区状态、退出前后临时设置恢复时机以及不自动重启原 Debug 实例；将受阻说明独立成条。

### 设计意图

保持 `55472f803` 确立的“先构建、再停旧实例、验收后由用户在 Xcode 重启”主流程，补齐多 Xcode 窗口归属核对、测试宿主共享资源冲突、退出确认防误拉起及收尾设置恢复时序等可执行细节；因正常退出路径同步刷写生词本队列且尚未实测附加调试场景，不引入 `SIGTERM` 回退，也不回改历史记录。

### 验证

- `git diff --check` 与 `git diff --cached --check`：通过（无输出，退出码 `0`）。
- `git status --short` 与锚点/出站链接核对：通过（链接与 `#测试与验证原则`、`#应用实例与界面验证`、`#界面验证与截图` 均有效）。
- 未运行：Xcode 构建、单元测试与实机 UI 验收（纯文档修改）。

### 受影响文件

- `docs/agents/build-and-test.md`
- `docs/histories/2026-12/2026-12-05-refine-build-and-test-guide.md`

### 后续事项

- None
