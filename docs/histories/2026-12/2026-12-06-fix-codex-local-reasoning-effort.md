## 2026-12-07 | 任务：移除 Codex 失效的 minimal 思考程度并静默迁移为 low

**Links:** [Issue #1230](https://github.com/tisfeng/Easydict/issues/1230), [PR #1437](https://github.com/tisfeng/Easydict/pull/1437), [执行计划](../../exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按照最新 Codex 模型不再支持 `minimal` 思考程度的现状重构修复方案：从选项中直接移除 `minimal`，静默将 Easydict 已保存的 `minimal` 配置改为 `low` 保存，并在用户外部 Codex 配置文件为 `minimal` 时于使用阶段透明替换为 `low`，不新增 UI 提示；测试后还原设置并使用 `--force-with-lease` 更新 `fix/codex-local-reasoning-effort` 与 PR #1437。

### 变更

- 移除 `CodexReasoningEffort.minimal` 枚举分支、`localOptions` 中的 `.minimal` 与 `Easydict/App/Localizable.xcstrings` 中未使用的 `"service.codex_cli.reasoning_effort.minimal"` 条目。
- 在 `CodexConfigMigration` 新增 `minimalEffortKeys(in:)` 与 `migrateMinimalEffortIfNeeded(forKey:in:)`，同时覆盖 `EZCodexCLIReasoningEffort*` 与 `EZCodexCLICodexManagedReasoningEffort*` 两套键族，并在 `LocalStorage.init()` 启动时自动将已保存的 `"minimal"` 静默迁移为 `"low"`。
- 在 `CodexServiceConfig.effortKey(uuid:mode:migrate:)` 中支持 `migrate: false` 无写回读取（在 `init(uuid:)` 中直接将原始 `"minimal"` 解析为 `.low`，避免 `CodexRequestCoordinator` 锁内写入 `Defaults` 触发 KVO 死锁）；`CodexService.reasoningEffortKey` 统一复用 `CodexServiceConfig.effortKey(uuid: uuid, mode: .localCLI)`。
- 在 `CodexAppServer` 的 `Session` 中保存 `configuredReasoningEffort`，在 `thread/start` 前本地捕获配置并通过 `resolvedTurnEffort(explicitEffort:threadResponse:configuredEffort:isLocalCLI:)` 将继承自用户 `~/.codex/config.toml` 的本机 `"minimal"` 在 `turn/start` 透明替换为 `"low"`。
- 更新 `CodexServiceTests` 与 `CodexConfigMigrationTests`，新增托管键/本机键快照不变量与迁移测试以及 `resolvedTurnEffort` 替换测试，并完成 [执行计划](../../exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md) 归档。

### 设计意图

此前按动态探测/回退重试的实现会引入过多状态管理与 UI 反馈复杂度；由于最新 Codex 模型已统一废弃 `minimal` 并由官方建议迁移至 `low`，直接移除 `.minimal`、启动/配置迁移持久化键值并在 `turn/start` 层对继承自外部 `config.toml` 的 `"minimal"` 做一次纯函数替换，即可在不修改用户外部配置文件且不打扰用户界面的前提下彻底消除 `400` 报错，同时守住锁内零写回的线程安全边界。

### 验证

- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CodexServiceTests -only-testing:EasydictTests/CodexConfigMigrationTests -only-testing:EasydictTests/CodexRequestCoordinatorTests -only-testing:EasydictTests/CodexStreamInvalidationTests -only-testing:EasydictTests/CodexCLIRunnerTests -only-testing:EasydictTests/CodexCLIRunnerEnvironmentTests`：6 个 suite 共 100 项测试全部通过。
- `.agents/scripts/agent-xcodebuild.sh build`：Debug 构建成功。
- `LocalEnvironment` 实测（`CodexFormulaImageTests`）：2 项测试通过。
- 隔离 `CODEX_HOME` 真实本机 `codex 0.174.0` 实测：验证 `config.toml` 为 `minimal` 或 `high` 搭配 `.default` 时均可成功翻译且无 `400`（临时测试已于最终单测前清理）。
- `jq -es 'length == 1' Easydict/App/Localizable.xcstrings >/dev/null` 与 `git diff --check origin/dev`：全部通过。
- 手动检查（Debug UI）：以用户当前启用的服务验证启动自动将 `EZCodexCLIReasoningEffortKey` 从 `"minimal"` 迁移为 `"low"`，固定悬浮窗查询 `"Good morning, world!"` 时 Codex 正常返回 `"世界，早上好！"`，设置页正确显示 `思考程度: 低`。
- Codex 只读交叉审查：完成 2 轮复核并采纳 P3 建议补全托管键快照/迁移测试后，确认无剩余 P0/P1/P2 问题。

### 受影响文件

- `Easydict/App/Localizable.xcstrings`
- `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
- `Easydict/Swift/Service/Codex/Configuration/CodexConfigMigration.swift`
- `Easydict/Swift/Service/Codex/Configuration/CodexReasoningEffort.swift`
- `Easydict/Swift/Service/Codex/Configuration/CodexServiceConfig.swift`
- `Easydict/Swift/Service/Codex/Service/CodexService.swift`
- `Easydict/Swift/Service/Model/Storage/LocalStorage.swift`
- `EasydictTests/Service/Codex/Configuration/CodexConfigMigrationTests.swift`
- `EasydictTests/Service/Codex/Service/CodexServiceTests.swift`
- `docs/exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`
- `docs/histories/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`

### 后续事项

- None
