## 2026-12-05 | 任务：补充测试入库准入原则与 Xcode 调试会话恢复规则

**Links:** [构建与测试](../../agents/build-and-test.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

补充入库测试用例必须必要、紧凑、具备长期维护价值并禁止临时测试入库；在任务停止过用户运行中的 Xcode 调试会话时，测后于同一 Xcode 工作区默认用 **Product > Run** 编译并运行最新代码以恢复调试。

### 变更

- 在 `docs/agents/build-and-test.md` 第 42 行衔接共享资源冲突时的 Xcode 会话启停与恢复入口。
- 更新第 46 行收尾规则：若本任务此前停止了用户的 Xcode 调试会话，测后需在同一 `Easydict` Xcode 工作区默认通过 **Product > Run**（或对应工作区的 Xcode `run`）编译并运行最新代码以恢复调试会话；测试前未运行时不凭空启动；工作区归属不明、缺少自动化权限或启动失败时绝不回退 `open`，在交付中说明并交由用户手动运行。
- 在第 51 行补充入库测试用例质量准入要求：必须必要、紧凑、聚焦核心行为或高价值回归边界并具备长期保留价值，禁止临时排查、一次性验证或复述琐碎实现细节的测试入库。
- 遵循 `AGENTS.md` 单一职责约定，未修改 `AGENTS.md`。

### 设计意图

防止项目累积无用臃肿的一次性测试；在保留不产生脱离 Xcode 孤立进程边界的前提下，通过同一工作区的 **Product > Run** 自动恢复被打断的手动调试会话，且在归属不明或权限受限时明确拒绝回退 `open`。

### 验证

- `git diff --check` 与 `git diff --cached --check`：通过（无输出，退出码 `0`）。
- `git status --short`、相对链接与锚点（`#测试与验证原则`、`#应用实例与界面验证`、`#界面验证与截图`）检查：通过。
- 未运行：Xcode 构建、单元测试与实机 UI 验收（纯文档修改）。

### 受影响文件

- `docs/agents/build-and-test.md`
- `docs/histories/2026-12/2026-12-05-test-admission-and-xcode-restart.md`

### 后续事项

- None
