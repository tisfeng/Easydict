# 精简面向 Agent 的非结构化文本并强化机械检查

- 状态：completed
- 创建日期：2026-12-07
- 完成日期：2026-12-07
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

依据面向智能体的非结构化文本审计原则，仓库中大量可由编译器、Linter、脚本或测试强制执行的约束目前仍停留在 Markdown 文档中，而 `AGENTS.md` / `docs/agents/` / `docs/design-docs/` 中还存在过时描述、重复信息与冗长的状态机式操作剧本。同时需要移除体积庞大（约 263 KB）的 `fireworks-tech-graph` 外部 Skill，并在上游 `skills` 仓库新开对话推进对应精简。

## 目标与范围

- 目标结果：
  1. 从 Easydict 移除 `fireworks-tech-graph` 及其锁/忽略/基线引用。
  2. 迁移存量 `.foregroundColor(` 与 `Image(systemName:)` 调用，并在 `.swiftlint.yml` 落地 `error` 级 `custom_rules`，同时在 PR CI 补全 SwiftLint 检查。
  3. 新增 `.agents/scripts/agent-preflight.py` 与 `.agents/scripts/agent-debug-app.py`，将静态预检与 Debug 实例/Xcode 会话管理脚本化。
  4. 精简 `AGENTS.md`、`docs/agents/`、`.agents/scripts/README.md`、`docs/design-docs/application-architecture.md`、`docs/exec-plans/README.md`、`docs/histories/README.md` 与 `docs/references/`，收窄 `histories/` 强制触发门槛。
  5. 通过 `ConversationService/CreateConversation` 在 `skills` 项目新开对话推进上游改造。
- 允许修改路径：`AGENTS.md`、`.swiftlint.yml`、`.gitignore`、`skills-lock.json`、`.github/workflows/build-macos.yml`、`.agents/scripts/`、`.agents/skills/fireworks-tech-graph/`、`docs/`、`Easydict/Swift/`
- 同任务 history：`docs/histories/2026-12/2026-12-07-slim-agent-unstructured-text.md`
- 用户限制：按推荐全量执行；不改动 6 个 `tisfeng/skills` 受管快照；不 push。
- 非目标：不重构无关业务模块；不清除存量 53 个历史 `.xcstrings` 非标准 key。
- 验收标准：`swiftlint lint --strict` 0 违规、`agent-xcodebuild.sh build` 与 `UtilityFunctionsTests` 通过、`agent-preflight.py` 通过、`review` 审查通过、新开 `skills` 对话成功、完成归档并提交。

## 工作计划

1. 创建并维护本执行计划。
2. 移除 `fireworks-tech-graph` 目录及配置/文档引用。
3. 迁移 18 处 `.foregroundColor(` 与 3 处 `Image(systemName:)`。
4. 在 `.swiftlint.yml` 增加 `custom_rules`，并在 `.github/workflows/build-macos.yml` 增加 `Run SwiftLint` 步骤。
5. 实现 `.agents/scripts/agent-preflight.py` 与 `.agents/scripts/agent-debug-app.py`。
6. 精简并更新 `AGENTS.md`、`docs/agents/`、`.agents/scripts/README.md`、`docs/design-docs/`、`docs/exec-plans/README.md`、`docs/histories/README.md` 与 `docs/references/`。
7. 在 `skills` 项目新开对话发起对应精简与加固任务。
8. 全量验证、`review` 审查、归档 plan/history 并创建本地提交。

## 风险与决策

- `no_direct_user_defaults` 规则在全库验证中发现 `Easydict/App/EasydictApp.swift:43` 合法注册 macOS 26 系统 key `NSAutoFillHeuristicsEnabled`，已将其加入 `excluded` 正则。
- 19 个已有源码与测试文件含历史 Agent 作者头，而现有规则要求保留现有文件头；故将新文件作者头检查放在 `agent-preflight.py` 针对新增源码/测试文件强制执行，不修改既有文件头。
- `build-macos.yml` 中 `EASYDICT_RELEASE_PACKAGING=YES` 会跳过 Xcode Build Phase 中的 SwiftLint，因此在 CI 中显式运行 `swiftlint lint --strict`。
- `Localizable.xcstrings` 存量 577 个 key 中有 53 个历史非标准 key，`agent-preflight.py` 仅校验相对基线新增的 key。

## 进度

- [x] 创建执行计划
- [x] 移除 `fireworks-tech-graph`
- [x] 迁移 SwiftUI 旧调用
- [x] 添加 SwiftLint `custom_rules` 与 CI 检查
- [x] 实现 `agent-preflight.py` 与 `agent-debug-app.py`
- [x] 精简与更新面向 Agent 文档
- [x] 在 `skills` 项目新开对话（`0cd7d409-d100-49d2-966f-8ec39793eab9`）
- [x] 验证、Review、归档与提交

## 验证

- `swiftlint lint --strict`：458 个文件 0 违规；合成负向样本均正确命中 `no_foreground_color`、`use_sf_safe_symbols` 与 `no_direct_user_defaults`。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：构建成功（exit 0，CAS 99% 命中）。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests CODE_SIGNING_ALLOWED=NO`：13 个用例全部通过（exit 0）。
- `.agents/scripts/agent-debug-app.py status`：只读正常输出运行中的 `Easydict-debug` 实例与 Xcode 工作区；`verify_app_bundle` 临时单测拒绝正式版 bundle ID 并放行 Debug bundle ID。
- `.agents/scripts/agent-preflight.py`：全部已启用检查项 PASS；临时目录负向单测验证了新增小写文件头/Agent 作者头、损坏 Markdown 链接/锚点及 Python 语法错误拦截。
- `review` 审查：修复了 `agent-preflight.py` 未传 `-uall` 导致漏检未跟踪新目录内文件、Markdown Setext 误判，以及 `agent-debug-app.py` 解析含空格与连字符路径和 PID 子串匹配的边界问题。

## 完成条件

- 上述所有验证通过，`review` 无未解决的有效 finding，plan 归档至 `docs/exec-plans/completed/2026-12/`，创建对应的 history 与本地提交。
