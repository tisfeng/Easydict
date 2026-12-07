## 2026-12-07 | 任务：支持 Easydict 中英文双语发布日志

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-07-bilingual-release-notes.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

改进 Easydict 发布日志显示：GitHub Release 页面同时显示中英文日志（先英文、后中文）；Sparkle 应用内更新窗口根据 macOS 系统环境语言显示（简体与繁体中文显示简体中文日志，其他语言回退显示英文日志），不修改客户端代码；并基于最新 `dev` 更新 `changelog/2.28.0.md` 做双语预览验证。

### 变更

- 改造 `.agents/skills/release-easydict/scripts/release_pkg/notes_sync.py`：
  - 新增 `parse_notes_sections`、`render_appcast_descriptions`、`descriptions_sha256`，支持单文件成对注释标记（`<!-- release-notes:en:start/end -->`、`---`、`<!-- release-notes:zh:start/end -->` 及可选末尾 `<!-- release-notes:shared:start/end -->` 共享媒体区块），严格校验顺序、非空与区块外内容，并兼容历史单语日志；
  - 更新 `notes_metadata` 与 `notes_cli`（新增 `validate --require-bilingual` 与 `render --lang en|zh`），渲染单语 Sparkle 描述时自动将 `shared` 区块附于各语言正文之后；
  - 修复 `parse_release_notes_entries` 在双语文件下重复计数 PR/commit 的问题，从英文主区块解析结构化条目并校验中英文 PR/commit 引用集合 1:1 一致；
  - 更新 `sync-notes`（`build_appcast_candidate`、`build_preview`、`prepare_git_sync`、远端验证）支持多 `<description xml:lang="...">` 写入与对比，以及单语向双语升级预览。
- 改造 `.agents/skills/release-easydict/scripts/release_pkg/appcast.py` 与 `lifecycle.py`：
  - 新增 `read_item_descriptions`、`replace_item_descriptions`、`canonical_item_without_descriptions`，按 `en` → `zh-Hans` → `zh-Hant` 顺序写入并校验显式 `xml:lang` 描述；
  - 在 `step_preflight_release` 对新版本启用 `require_bilingual=True`。
- 更新 `changelog/README.md`、`.agents/skills/release-easydict/SKILL.md`、`.agents/skills/release-easydict/references/release-workflow.md`、`docs/releases/easydict.md`。
- 将 `changelog/2.28.0.md` 更新为先英文后中文的双语格式，并在末尾 `shared` 区块保留线上 GitHub Release `2.28.0` 的 2 张附加截图（未写远端）。
- 补充 `test_release_notes.py`、`test_release_appcast.py`、`test_release_github_verify.py`、`test_release_lifecycle.py` 单元测试与夹具。

### 设计意图

利用 Sparkle 原生基于 `NSBundle.preferredLocalizations(from:)` 的 `<description xml:lang="...">` 多语言匹配能力，在零客户端代码改动下兼容所有已发布旧版本。实测 Apple 平台无法将裸 `zh` 回退匹配到 `zh-Hant`，因此 appcast 显式按 `en` → `zh-Hans` → `zh-Hant` 输出三份描述节点（`zh-Hant` 直接复用简体中文 HTML），既避免 Sparkle `SULogLevelError`（禁止混用无属性 `<description>`），又保持单份 `changelog/<version>.md` 与 GitHub Release 正文 1:1 一致。

### 验证

- `run_fast.py`（隔离 `Markdown==3.8.1` venv）：54 项单元测试全部通过（`Ran 54 tests in 3.997s`, `OK`）。
- Python 编译检查、Bash `bash -n` 语法检查、`asc-workflow.json` JSON 校验与 `git diff --check` 全部通过。
- 真实 Sparkle 2.10.1 `generate_appcast` 跨版本回归测试：在含 3 个 `<description xml:lang="...">` 的 `2.28.0` 条目上生成 `2.29.0` 候选并通过 `validate_appcast`。
- Sparkle 2.10.1 更新弹窗真机实测（本地 HTTP feed + `zh-Hans` / `zh-Hant` / `en` / `ja` 四语言启动参数）：`zh-Hans`/`zh-Hant` 展示中文日志，`en`/`ja` 展示英文日志，无 `SULogLevelError`。
- `release_notes.py validate --file changelog/2.28.0.md --version 2.28.0 --require-bilingual` 与 `render --lang en|zh`（均包含 2 张共享截图）通过；隔离临时克隆中运行只读 `release-easydict.sh sync-notes 2.28.0` 预览通过，保留线上 2 张截图无删减。
- 按 `.agents/skills/review/SKILL.md` 完成全量差异审查，未发现未处理缺陷。

### 受影响文件

- `.agents/skills/release-easydict/SKILL.md`
- `.agents/skills/release-easydict/references/release-workflow.md`
- `.agents/skills/release-easydict/scripts/release_pkg/appcast.py`
- `.agents/skills/release-easydict/scripts/release_pkg/lifecycle.py`
- `.agents/skills/release-easydict/scripts/release_pkg/notes_sync.py`
- `.agents/skills/release-easydict/tests/test_release_appcast.py`
- `.agents/skills/release-easydict/tests/test_release_github_verify.py`
- `.agents/skills/release-easydict/tests/test_release_lifecycle.py`
- `.agents/skills/release-easydict/tests/test_release_notes.py`
- `changelog/2.28.0.md`
- `changelog/README.md`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-07-bilingual-release-notes.md`
- `docs/histories/2026-12/2026-12-07-bilingual-release-notes.md`

### 后续事项

- 本任务未执行 `sync-notes 2.28.0 --execute` 与 `git push`；若需同步 `2.28.0` 至远端，请在具备与 `origin/main` 对齐的本地 `main` 分支并合入变更后执行 `sync-notes 2.28.0 --execute`。
