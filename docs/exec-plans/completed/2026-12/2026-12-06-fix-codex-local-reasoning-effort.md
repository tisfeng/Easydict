# 修复本机 Codex CLI 思考程度兼容与 400 错误（#1230）

- 状态：completed
- 创建日期：2026-12-06
- 负责人：Unknown
- 关联 Issue/PR：https://github.com/tisfeng/Easydict/issues/1230

## 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

Easydict 2.28.0 / 当前 `dev` 在本机 Codex CLI 路径启动 App Server 时已禁用 `web_search`，但翻译与 OCR 请求仍存在两条直接触发 HTTP 400（`unsupported_value`）的路径：
1. Easydict 已保存旧 `minimal`（或当前模型不支持的值），未打开设置页直接查询时，`CodexAppServer.translate` 仅检查枚举成员并直接透传到 `turn/start.effort`；
2. Easydict 选 `.default` 省略 `effort`，但 `~/.codex/config.toml` 配置了当前模型不支持的 `model_reasoning_effort`（如 `minimal`），App Server 继承该值导致 400。

此外，设置页目前在模型留空时仅匹配 `isDefault` 而忽略 `config.toml` 的 `model`，且加载目录后会直接改写 `localEffort`，可能误取消正在进行的翻译请求。

## 目标与范围

- 目标结果：本机 Codex CLI 文本翻译、OCR 与截图翻译在请求前按可信模型能力解析 `effort`，必要时在 `thread/start.config` 预注入并在 `thread/start` 回包后复核发往 `turn/start`，消除两类 400；设置页同步按同一优先级解析模型并仅展示回退提示，不静默写回 `localEffort`、不触发误取消。
- 允许修改路径：
  - `Easydict/Swift/Service/Codex/Configuration/CodexServiceConfig.swift`
  - `Easydict/Swift/Service/Codex/AppServer/CodexAppServerProcess.swift`
  - `Easydict/Swift/Service/Codex/AppServer/CodexAppServer.swift`
  - `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/CodexCLIServiceConfigurationView.swift`
  - `Easydict/App/Localizable.xcstrings`
  - `EasydictTests/Service/Codex/Service/CodexServiceTests.swift`
  - 本任务 plan 与 history 文档
- 同任务 history：`docs/histories/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`
- 用户限制：按默认推荐实现并验收（设置页不静默改写已保存 `localEffort`）；不修改仓库中已有的无关未提交变更（`release-easydict`、`docs/releases/easydict.md` 等）；不 push 或执行外部写入。
- 非目标：不合并本机 CLI 与托管模式；不修改遗留 `CodexCLIRunner.swift` 与托管 `0.153.4` 运行时；不修改 `project.pbxproj`。
- 验收标准：单元测试与协议测试全部通过；真实本机 Codex CLI `0.174.0` 验证保存 `minimal`、`.default` 继承 `minimal` 均自动以 `low` 成功翻译，合法继承 `high` 保留 `high`；Debug UI 验收设置页与查询窗口正常并保留脱敏截图。

## 工作计划

1. 创建执行计划并核实 SwiftLint 与本地环境配置。
2. 在 `CodexServiceConfig.swift` 实现 `CodexLocalConfigSummary`、目录可信边界判定、`CodexLocalEffortResolution`、模型查找优先级及纯函数 `resolveLocalEffort`。
3. 在 `CodexAppServerProcess.swift` 与 `CodexAppServer.swift` 扩展 `LocalModel`/`LocalModelContext`、`config/read` 摘要缓存、非致命 `model/list` 查询（含分页总预算、TTL 缓存、并发合并、失败退避与立即取消）、`thread/start.config` 预注入与回包后复核，以及目录等待后的 MCP 隔离强制复核。
4. 更新 `CodexCLIServiceConfigurationView.swift` 与 `Localizable.xcstrings`，移除打开设置页对 `localEffort` 的自动写回，补齐保存值回退与 `.default` 继承失败多语言提示文案。
5. 在 `CodexServiceTests.swift` 补充表驱动单元测试与基于本地 stdio fake App Server 的协议测试。
6. 运行定向单元测试、真实本机 `LocalEnvironment` 测试、真实 `0.174.0` CLI 端到端场景测试，以及 Debug App 构建与界面截图验收。
7. 执行代码审查与 Codex 只读交叉审查，解决所有有效 finding 并复测后归档 plan、记录 history 并创建本地提交。

## 风险与决策

- **回退策略**：显式或继承的 `minimal` 不受当前模型支持时，优先回退到受支持的 `low`（贴近低推理延迟意图），否则回退受支持的 `defaultReasoningEffort`，均不可用则本地报错。其他不支持的显式值（如 `ultra`）回落到默认规则，保留合法继承值。
- **能力未知放行（fail-open）**：第三方 proxy/自定义 provider 且无显式 `model_catalog_json`/`model_catalog_url`、模型未命中、能力列表为空或 `model/list` 超时/失败时，通过 `.passThroughExplicit` / `.useInherited` 透传，不写入 `thread/start.config`。
- **共享 Session 保护与冷缓存预算**：实测本机 `codex 0.174.0` 在冷缓存（缺少或过期 `models_cache.json`）下执行 `model/list` 远端刷新耗时约 `3.5s–5.2s`（热缓存约 `44ms`，同 Session 缓存命中 `0ms`）；为避免 2s 过早超时导致真实场景退化回 400，分页总超时预算采用 `10.0s`（`fatalOnTimeout: false`，绝不终止共享 Session），同时当 Easydict 与 CLI 配置均未指定 effort 时走快路径完全跳过 `model/list`。
- **等待后 MCP 隔离复核**：若请求实际经历了异步 `model/list` RPC 等待，在 `thread/start` 前强制执行一次 `config/read` MCP 隔离复核并更新最终信任状态，消除等待窗口竞态。
- **设置页不写回**：移除 `.task` 对 `localEffort` 的写回，避免触发 `CodexRequestCoordinator` 取消在途请求；未知能力时保留 Picker 对已保存选项的展示，避免退化为「请选择」。

## 进度

- [x] Step 1：创建并核对执行计划与环境约束。
- [x] Step 2：实现配置摘要、可信边界与纯函数 effort 解析。
- [x] Step 3：实现 `CodexAppServer` 运行时能力获取、缓存、预注入、MCP 后置复核与回包校准。
- [x] Step 4：更新设置页与 7 语种文案。
- [x] Step 5：补充单元测试与 App Server 协议测试。
- [x] Step 6：完成单测、真实 `codex 0.174.0` 实测与 Debug UI 截图验收。
- [x] Step 7：完成审查、Codex 交叉确认、文档归档与本地提交。

## 验证

- **定向单元与协议测试**（最终修改后复跑）：`.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/CodexServiceTests -only-testing:EasydictTests/CodexRequestCoordinatorTests -only-testing:EasydictTests/CodexStreamInvalidationTests -only-testing:EasydictTests/CodexCLIRunnerTests -only-testing:EasydictTests/CodexCLIRunnerEnvironmentTests` — 5 个测试套件共 99 项测试全部通过（含 `server.cancel` 0.045s 立即唤醒、`model/list` 等待期间 MCP 注入拦截、分页总预算、显式 `high` 错配回退、反向 `minimal` 恢复、默认配置快路径等）。
- **真实本机 `codex 0.174.0` 端到端实测**：
  - `LocalEnvironment` `CodexFormulaImageTests`（2 项真实识图与流式公式翻译测试）：全部通过；
  - `CombinedOCRTranslationTests/codexReturnsBothLanguages(repetition:)`：3 次重复均成功返回真实 Codex 原文与译文（无 400），仅因模型对测试图字符的 OCR 差异（`EDLUNA–4736` 短破折号、`R_\delta` 识别为 delta）未命中严格子串断言；
  - 隔离临时 `CODEX_HOME` 实测 `gpt-6.2-sol` 3 个核心场景：保存 `minimal` → 自动注入 `low` 并译出「你好，世界」；`.default` 继承 `config.toml` `minimal` → 自动注入 `low` 并译出「早上好」；`.default` 继承 `high` → 保持透传并译出「谢谢」。实测 `codex 0.174.0` 冷 `models_cache.json` 下 `model/list` 为 `3.554s–5.138s`，热缓存为 `0.044s`；验证临时测试已按仓库规则在交付前移除。
- **Debug 构建与 UI 界面实测截图**：
  - 构建最终 `Easydict-debug.app` 并临时配置 `localCLI` + `minimal` 实测（未打开设置页直接主窗口查询 `"Good morning, world!"` 成功返回「世界，早上好！」；打开设置页确认 `EZCodexCLIReasoningEffortKey` 仍为 `minimal` 未被改写，且橙色提示显示「已保存的思考程度不被当前模型支持，请求时将自动使用「低」，原保存值未修改。」）。
  - 验收并重新捕获最终版本界面截图后，已退出临时实例、恢复原 Defaults 并恢复用户的 Xcode 调试会话。
- **基线与格式检查**：`git diff --check -- Easydict/ EasydictTests/` 与 `jq -es 'length == 1' Easydict/App/Localizable.xcstrings >/dev/null` 均通过。

## 完成条件

- 全部定向单测、协议测试、真实 Codex CLI 0.174.0 验收与 UI 截图验收完成。
- 代码审查与 Codex 交叉审查无未解决有效缺陷，`git diff --check` 与 `Localizable.xcstrings` 校验通过。
- 计划归档至 `docs/exec-plans/completed/2026-12/2026-12-06-fix-codex-local-reasoning-effort.md`，history 写入完成，并仅将本任务相关文件提交至本地分支。
