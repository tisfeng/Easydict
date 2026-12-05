# 优化本机 Codex CLI OCR 与翻译启动耗时

- 状态：completed
- 创建日期：2026-12-02
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

排查 Easydict Debug 的静默截图 OCR 日志（`17:11` 与 `16:21`）及 `~/.codex/logs_2.sqlite` 发现，单次本机 Codex CLI 截图 OCR 耗时 13.6~16.2 秒中，真正模型推理仅约 2 秒，其余耗时集中在三处：

1. **P0（同步 `model/list` 阻塞）**：`CodexAppServer.translate()` 在 `imageURL != nil` 且 `runtime == nil` 时每次都同步调用 `localModelList()`。不仅毫无缓存，且当本机 `models_cache.json` 出现跨客户端版本不匹配（`0.171.0` vs `0.172.0`）或缓存过期时，会触发在线 `GET /backend-api/codex/models` 请求阻塞 3.7~4.3 秒；同时在用户未显式配置本地模型时，图片路径强制取 `isDefault` 模型，意外覆盖了 `~/.codex/config.toml` 的默认模型。
2. **P1（本地 CLI 未关闭无关 Agent 能力）**：与托管模式 `CodexRuntime` 相比，`CodexCLIInstallation.configureAppServer` 未关闭 `skills.bundled`、`skills.include_instructions`、`check_for_update_on_startup`、`memories`、`goals`、`skill_search`、`remote_plugin`，导致触发大量 `shadow_selection_experiment` 与额外上下文（单张小图消耗约 17.5k tokens）。另外经过实测验证，本地 CLI 无法通过 `model_providers.openai.supports_websockets=false` 关闭 WebSocket（Codex 0.172.0 报保留内置 provider 错误 `Error: model_providers contains reserved built-in provider IDs: openai`），且全局 `responses_websockets` feature flag 已移除、全局改写 `model_provider` 会破坏自定义 provider 用户，因此本任务保持传输方式不变并记录该评估结论。
3. **P2（MCP 隔离冷启动二次重启、重复 `config/read` 与较短空闲超时）**：`ensureSession` 首次冷启动不带禁用参数，通过 `config/read` 发现用户 `config.toml` 中启用的 MCP 服务器后杀死进程并二次重启；初始化完成紧接着的第一次 `translate()` 又立即重发一次相同 `cwd` 的 `config/read`；且 `idleTimeout = 300` 秒偏短，间隔几分钟截图即退回冷启动。

## 目标与范围

- 目标结果：按 P0 + P1 + P2 方案消除请求热路径上的同步 `model/list` 阻塞，裁减本地 CLI 无关 Agent 能力，优化冷启动 MCP 隔离为单次启动、去重首轮重复 `config/read` 并延长空闲保活窗口，同时严格保留 MCP 隔离与沙箱安全契约。
- 允许修改路径：
  - `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
  - `Easydict/Swift/Service/Codex/AppServer/CodexMCPIsolation.swift`
  - `Easydict/Swift/Service/Codex/LocalCLI/CodexCLIInstallation.swift`
  - `docs/exec-plans/completed/2026-12/2026-12-02-optimize-codex-ocr-latency.md`
  - `docs/histories/2026-12/2026-12-02-optimize-codex-ocr-latency.md`
- 同任务 history：`docs/histories/2026-12/2026-12-02-optimize-codex-ocr-latency.md`
- 用户限制：
  - 基线工作区干净，分支 `fix_code_issue`，起始 HEAD `6cca0c041`。
  - 未经授权不新增或扩写测试文件、mock 或生产 hook；不修改 `project.pbxproj`。
  - 仅在本地提交，不 push、不合入其他分支。
- 非目标：
  - 不修改托管模式（`CodexRuntime`）的模型校验、catalog 与认证隔离逻辑。
  - 不修改 `CodexCLIInstallation.disabledToolFeatures`（保持与 `CodexCLIRunnerTests` 契约一致）。
  - 不强行改写保留的内置 `openai` provider 或用户自定义 `model_provider`（不执行 P3 默认推理强度调整）。
- 验收标准：
  - `CodexAppServer.translate()` 不再在本地图片请求路径调用 `localModelList()`；空模型设置保持省略 `model` 字段以尊重 `~/.codex/config.toml`；静态校验 `CodexReasoningEffort`；后端不支持图片时仍映射到 `unavailableImageModel`。
  - `CodexCLIInstallation.configureAppServer` 注入向后兼容的 `-c` 参数禁用 skills/update/memories/goals/skill_search/remote_plugin，且 `codex-cli 0.172.0` 启动无 stderr 错误或警告。
  - 本地 CLI 冷启动通过解析 `config.toml` 预填 MCP 禁用列表并在单次启动内通过 `config/read` 复核（保留失败回退与二次探测兜底），新初始化会话的首个线程跳过重复 `config/read`，`idleTimeout` 提升至 1800 秒。
  - 既有 Codex 单元测试与 `LocalEnvironment/CodexFormulaImageTests` 全部通过，并通过 `~/.codex/logs_2.sqlite` 核实单次启动、无热路径 `model/list`、无重复 `config/read` 及 token 下降。

## 工作计划

1. 创建本执行计划并确认工作树基线（`6cca0c041`）。
2. P0：修改 `CodexAppServer.swift`，移除 `translate()` 对 `localModelList()` 的同步调用，改为静态校验推理强度并保留后端图片不支持错误映射。
3. P1：修改 `CodexCLIInstallation.swift`，在 `configureAppServer` 中追加 `-c` 禁用参数，并保留 `disabledToolFeatures` 原状；记录对 `supports_websockets=false` 的实测评估结论。
4. P2：在 `CodexMCPIsolation.swift` 与 `CodexCLIInstallation.swift` 增加 `config.toml` MCP 表名预解析；在 `CodexAppServer.swift` 实现乐观单次启动与安全回退、新会话首轮 `config/read` 去重及 `idleTimeout = 1800`。
5. 运行 Default 计划 Codex 单测与 `LocalEnvironment/CodexFormulaImageTests` 真实识图/翻译测试，检查 `~/.codex/logs_2.sqlite` 与 `git diff --check`。
6. 按 `review` 技能审查全部变更，修复有效 finding 后复验；更新并归档本计划与 history，并按 `git-commit` 技能创建本地提交。

## 风险与决策

- **WebSocket 直连评估结论（不启用 `supports_websockets=false`）**：实测 `codex-cli 0.172.0` 拒绝 `-c model_providers.openai.supports_websockets=false`（报错 `reserved built-in provider IDs: openai`），`responses_websockets` feature flag 已被移除，且强制指定 `model_provider` 会破坏使用自定义 provider 的用户配置，因此不在本地 CLI 强行禁用 WebSocket。
- **TOML 预解析与 `invalid transport` 风险**：实测若 `-c mcp_servers={"<name>"={enabled=false}}` 传入了 `config.toml` 中不存在的服务名，Codex 会直接启动失败（`Error: invalid transport in mcp_servers.<name>`）。因此预发现的列表仅作为单次启动的乐观提示：`ensureSession` 在启动异常时自动回退一次无预填列表的原有探测路径，确保兼容性；`config/read` 严格复核始终保留。
- **测试边界**：不新增测试文件；`configuredServerNames(in:)`、`ensureSession` 失败回退分支及 `translationError` 图片错误映射通过代码审查和实际 CLI 实测覆盖，并建议后续授权补充单测。

## 进度

- [x] 创建本执行计划并确认基线 `6cca0c041`
- [x] 完成 P0：移除热路径同步 `model/list`
- [x] 完成 P1：收紧本地 CLI 启动参数
- [x] 完成 P2：单次 MCP 隔离启动、`config/read` 去重与延长空闲超时
- [x] 运行既有单测与 `CodexFormulaImageTests` 并核对 Codex 日志
- [x] 完成审查、归档文档与本地提交

## 验证

- Default 计划 Codex 单元测试（10 个套件，合计 129 项）：首次运行 9 个套件 115 项通过，`CodexComponentStoreTests.installsAndReusesVerifiedPackage()` 出现 1 次 `.waitTimedOut`；复用构建产物重跑 `CodexComponentStoreTests` 14/14 全部通过（0.531s）。
- `LocalEnvironment/CodexFormulaImageTests`（真实本机 `codex-cli 0.172.0`）：2 项全部通过（`OCR stream timing: first=7.73s total=9.41s deltas=89`，`Translation stream timing: first=5.71s total=7.52s updates=5`）。
- 核对 `~/.codex/logs_2.sqlite` 中对应进程 `pid:34947`：确认首次启动即单次通过 MCP 隔离（`initialize` 为 `request_id=1`，无二次重启）、`service.ocr` 自身未发起 `model/list`（仅测试夹具 `configuredLocalModel()` 调用了 `availableLocalModels()`）、无 `shadow_selection_experiment` 日志、无 `ERROR`/`WARN`、且单次总用量从早先的 17,527 tokens 降至 12,123 tokens。
- `git diff --check` 通过；本机未安装独立 `swiftlint`/`swiftformat` 命令（Xcode 构建内已启用相关构建阶段）。

## 完成条件

- [x] P0/P1/P2 代码修改完成，通过 `git diff --check`。
- [x] 全部受影响既有 Codex 单元测试与 `LocalEnvironment/CodexFormulaImageTests` 通过，并已核对 `~/.codex/logs_2.sqlite`。
- [x] 通过 `review` 技能审查且无未解决 finding。
- [x] 更新本计划状态为 `completed` 并归档至 `docs/exec-plans/completed/2026-12/2026-12-02-optimize-codex-ocr-latency.md`，完成同任务 history 与本地 Git 提交。
