# 移除 Codex 失效的 minimal 思考程度并静默迁移为 low

- 状态：completed
- 创建日期：2026-12-06
- 负责人：Antigravity
- 关联 Issue/PR：https://github.com/tisfeng/Easydict/issues/1230 / https://github.com/tisfeng/Easydict/pull/1437

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

在最新 Codex 模型（如 `gpt-6.2-sol` / `gpt-6.2-astra`）及本机 Codex CLI 环境下，`minimal` 思考程度已不再受支持，继续向 `turn/start` 发送 `effort: "minimal"` 会触发 HTTP `400`。用户明确要求保持设计简洁无感：直接移除 `CodexReasoningEffort.minimal`，将 Easydict 自身已保存的 `"minimal"` 静默迁移为 `"low"`，并在本机 CLI 配置为默认且用户 `~/.codex/config.toml` 仍残留 `minimal` 时于请求阶段透明替换为 `"low"`，不修改用户外部配置文件，也不新增 UI 提示。

## 目标与范围

- 目标结果：移除 `CodexReasoningEffort.minimal` 枚举项及对应本地化文案；静默迁移 `UserDefaults` 中托管模式与本机 CLI 模式下的 `"minimal"` 持久化值为 `"low"`；本机 CLI 使用默认配置且继承自 `config.toml` 的推理等级为 `"minimal"` 时，在 `turn/start` 请求中透明替换为 `"low"`。
- 允许修改路径：
  - `Easydict/Swift/Service/Codex/Configuration/CodexReasoningEffort.swift`
  - `Easydict/Swift/Service/Codex/Configuration/CodexConfigMigration.swift`
  - `Easydict/Swift/Service/Codex/Configuration/CodexServiceConfig.swift`
  - `Easydict/Swift/Service/Codex/Service/CodexService.swift`
  - `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
  - `Easydict/Swift/Service/Model/Storage/LocalStorage.swift`
  - `Easydict/App/Localizable.xcstrings`
  - `EasydictTests/Service/Codex/Configuration/CodexConfigMigrationTests.swift`
  - `EasydictTests/Service/Codex/Service/CodexServiceTests.swift`
  - 本计划与同任务 history
- 同任务 history：`docs/histories/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`
- 用户限制：不修改用户 `~/.codex/config.toml`；不新增 UI 横幅或用户提示；仅在 `fix/codex-local-reasoning-effort` 分支上以 `--force-with-lease` 更新 PR #1437；UI 验证使用用户当前已启用的服务，并在结束后还原临时设置与 Xcode 调试会话。
- 非目标：不新增运行时降级重试状态机，也不修改 `CodexCLIServiceConfigurationView` 或 `CodexAppServerProcess`。
- 验收标准：Codex 相关单元测试通过、`Localizable.xcstrings` JSON 检查与 `git diff --check` 通过、Debug 构建成功、本机真实 `codex` CLI 与固定悬浮窗 / 设置界面实测通过，并完成 Codex 只读交叉审查。

## 工作计划

1. 在 `CodexReasoningEffort` 与 `Localizable.xcstrings` 中移除 `.minimal` 枚举项与 `"service.codex_cli.reasoning_effort.minimal"` 本地化条目，同时保留 `validateLocalOverride("minimal", ...)` 对历史/非法值回退与抛错边界。
2. 在 `CodexConfigMigration`、`LocalStorage`、`CodexServiceConfig` 与 `CodexService` 中实现启动批量迁移及按 key 迁移逻辑，并对锁内只读配置读取提供 `migrate: false` 无副作用解析，避免 `CodexRequestCoordinator` 锁内触发 KVO 死锁。
3. 在 `CodexAppServer` 的 `Session` 与 `resolvedTurnEffort(...)` 中读取初始会话配置并在 `turn/start` 透明将继承的本机 `"minimal"` 替换为 `"low"`。
4. 更新并补充 `CodexConfigMigrationTests` 与 `CodexServiceTests`，执行单元测试、真实环境实测、Debug UI 验收与 Codex 交叉审查。
5. 归档计划与 history，提交本地 commit 并更新 `fix/codex-local-reasoning-effort` 与 PR #1437。

## 风险与决策

- **锁内只读路径保护**：`CodexRequestCoordinator` 在 `NSLock` 保护下初始化 `CodexServiceConfig(uuid:)`；若在锁内改写 `UserDefaults` 会触发 `Defaults` KVO 并重入 `invalidate()` 导致死锁。因此 `effortKey(uuid:mode:migrate:)` 在锁内读取时传入 `migrate: false`，在返回前直接映射原始 `"minimal"` 为 `.low`，而实际写回迁移只在 `LocalStorage.init()` 启动阶段与写/UI 读取路径执行。
- **并发请求与响应回退保护**：`CodexAppServer` 在等待 `thread/start` 前本地捕获 `configuredEffort`，再由 `resolvedTurnEffort(explicitEffort:threadResponse:configuredEffort:isLocalCLI:)` 统一规范化本机继承的 `"minimal"`，避免并发会话互相覆盖及服务端在回包中透传 `"minimal"`。
- **兼容性策略**：不再保留 UI 中的 `.minimal` 选项，与最新 OpenAI Codex 模型（`gpt-6.2-sol`、`gpt-6.2-astra`）支持的等级保持一致，以静默迁移与请求层透明替换消除用户升级感知。

## 进度

- [x] 移除 `.minimal` 枚举项与本地化条目。
- [x] 完成 `UserDefaults` 托管与本机配置键的 `"minimal"` -> `"low"` 静默迁移及锁安全只读读取。
- [x] 完成 `CodexAppServer` 对 `~/.codex/config.toml` 继承 `"minimal"` 的请求期透明替换。
- [x] 完成单元测试、隔离 `CODEX_HOME` 实测、`CodexFormulaImageTests`、Debug UI 验收与 Codex 交叉审查并修复 P3 测试断言缺口。
- [x] 还原用户调试配置、重启 Xcode 调试会话，并准备归档提交与更新 PR #1437。

## 验证

- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CodexServiceTests -only-testing:EasydictTests/CodexConfigMigrationTests -only-testing:EasydictTests/CodexRequestCoordinatorTests -only-testing:EasydictTests/CodexStreamInvalidationTests -only-testing:EasydictTests/CodexCLIRunnerTests -only-testing:EasydictTests/CodexCLIRunnerEnvironmentTests`：6 个 suite 共 100 项测试全部通过。
- `.agents/scripts/agent-xcodebuild.sh build`：Debug 构建成功。
- `LocalEnvironment` 实测（`CodexFormulaImageTests`）：2 项测试全部通过。
- 隔离 `CODEX_HOME` 真实本机 `codex 0.174.0` 实测：`config.toml` 配置 `minimal` + `.default` 与 `high` + `.default` 均成功返回译文且未出现 `400`（临时测试已于最终单测前移除）。
- `jq -es 'length == 1' Easydict/App/Localizable.xcstrings >/dev/null` 与 `git diff --check origin/dev`：均通过。
- Debug UI 验收：启动注入 `EZCodexCLIReasoningEffortKey = "minimal"` 后自动迁移为 `"low"`；在固定悬浮窗使用用户已启用服务查询 `"Good morning, world!"` 时 Codex 正常流式返回 `"世界，早上好！"`；设置页显示 `思考程度: 低`，无额外提示横幅。
- Codex 只读交叉审查（2 轮）：最终确认无 P0/P1/P2 问题，并按 P3 建议补齐托管键非变更快照与迁移断言。

## 完成条件

- 所有代码、测试、本地化校验、UI 实测与交叉审查全部通过且问题已闭环。
- 本计划归档至 `docs/exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`，同任务 history 写入 `docs/histories/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`。
- 临时设置已还原，本地提交已创建，并已以 `--force-with-lease` 更新 PR #1437。
