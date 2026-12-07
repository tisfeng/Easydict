## 2026-12-07 | 任务：精简面向 Agent 的非结构化文本并强化机械检查

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-07-slim-agent-unstructured-text.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按照非结构化文本审计原则在 Easydict 落地全部推荐改进（下沉可自动化规则到 SwiftLint 与脚本、精简文档、收窄 `histories/` 触发门槛、移除 `fireworks-tech-graph`），并在 `skills` 项目新开对话推进上游精简。

### 变更

- 移除 `.agents/skills/fireworks-tech-graph/`（139 个文件）以及 `skills-lock.json`、`.gitignore`、`docs/agents/skills.md` 中的对应条目。
- 迁移 18 处 `.foregroundColor(...)` 至 `.foregroundStyle(...)` 及 3 处 `Image(systemName:)` 至 `SFSafeSymbols`，在 `.swiftlint.yml` 落地 `no_foreground_color`、`use_sf_safe_symbols` 与 `no_direct_user_defaults` 三条 `error` 级 `custom_rules`，并在 `.github/workflows/build-macos.yml` 补充 `Run SwiftLint` 步骤。
- 新增 `.agents/scripts/agent-preflight.py`（静态预检：空白/冲突标记、Shell/Python 语法、JSON/`.xcstrings` 校验与增量 key 命名、新增源码文件命名与禁用 Agent 作者头、Markdown 相对链接/锚点、SwiftLint）与 `.agents/scripts/agent-debug-app.py`（`status`/`stop`/`launch`/`cleanup` 安全管理 Debug 实例与 Xcode 会话）。
- 精简 `docs/agents/coding-guidelines.md`、`docs/agents/build-and-test.md`、`.agents/scripts/README.md`、`docs/design-docs/application-architecture.md`，删除过期的 `docs/references/astra-agent-guidance.md`（核心文档合计从 33,717 B 降至 27,738 B），并收窄 `AGENTS.md`、`docs/histories/README.md` 与 `docs/exec-plans/README.md` 的 `histories/` 触发条件。
- 通过 `ConversationService/CreateConversation` 在 `skills` 项目新建对话 `0cd7d409-d100-49d2-966f-8ec39793eab9` 发起上游 `tisfeng/skills` 精简任务。

### 设计意图

将自然语言规范中可确定性检查的部分下沉到 SwiftLint、CI 与 Python 脚本，仅在 Markdown 保留不可机械化的判断、安全边界与真实设计取舍，同时保留原有 19 个既有文件头与 53 个历史 `.xcstrings` key 以避免无谓存量扰动。

### 验证

- `swiftlint lint --strict`：458 个文件 0 违规；`--use-stdin` 合成样本命中全部 3 条 `custom_rules`。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：构建成功（exit 0）。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests CODE_SIGNING_ALLOWED=NO`：13 个用例全部通过（exit 0）。
- `.agents/scripts/agent-debug-app.py status` 与 `agent-preflight.py`：均通过，且临时负向单测验证通过。
- 手动检查：确认未修改 6 个 `tisfeng/skills` 受管快照及锁哈希，且 `fireworks-tech-graph` 在现行仓库路径中 0 残留。

### 受影响文件

- `AGENTS.md`
- `.gitignore`
- `.swiftlint.yml`
- `.github/workflows/build-macos.yml`
- `skills-lock.json`
- `.agents/scripts/README.md`
- `.agents/scripts/agent-debug-app.py`
- `.agents/scripts/agent-preflight.py`
- `.agents/skills/fireworks-tech-graph/*`（移除）
- `Easydict/Swift/Service/Apple/AppleOCREngine/View/OCRBandView.swift`
- `Easydict/Swift/View/AdvancedTabItemView.swift`
- `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/SecureTextField.swift`
- `Easydict/Swift/View/SettingView/Tabs/ServiceConfigurationView/ServiceCells.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/AboutTab.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/AdvancedTab.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/DisabledAppTab.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/FavoritesTab.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/GeneralTab.swift`
- `docs/agents/build-and-test.md`
- `docs/agents/coding-guidelines.md`
- `docs/agents/skills.md`
- `docs/design-docs/application-architecture.md`
- `docs/exec-plans/README.md`
- `docs/exec-plans/completed/2026-12/2026-12-07-slim-agent-unstructured-text.md`
- `docs/histories/README.md`
- `docs/histories/2026-12/2026-12-07-slim-agent-unstructured-text.md`
- `docs/references/README.md`
- `docs/references/astra-agent-guidance.md`（移除）

### 后续事项

- 在 `skills` 项目新开的对话 `0cd7d409-d100-49d2-966f-8ec39793eab9` 完成并发布新版后，再按需在 Easydict 同步受管 Skill 快照。
