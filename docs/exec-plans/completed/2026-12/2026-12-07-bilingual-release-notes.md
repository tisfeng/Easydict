# Easydict 中英文双语发布日志支持

- 状态：completed
- 创建日期：2026-12-07
- 负责人：Antigravity
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

Easydict 当前 `changelog/<version>.md` 与 `appcast.xml` 仅支持单语英文更新日志，导致：
1. GitHub Release 页面仅展示英文日志；
2. Sparkle 应用内更新窗口在简体/繁体中文 macOS 系统环境下仍展示英文日志。

本项目最新 `dev`（`1e5418bb0`）已将发布脚本重构整合进 `.agents/skills/release-easydict/scripts/release_pkg/`。需要基于该架构实现单源双语发布日志方案，并通过单元测试、`generate_appcast` 跨版本兼容实测、Sparkle 更新弹窗真机实测以及 `2.28.0` 的本地双语改造与预览验证。

## 目标与范围

- 目标结果：
  - `changelog/<version>.md` 采用单文件双语分区（先英文 `<!-- release-notes:en:start/end -->`，`---`，后中文 `<!-- release-notes:zh:start/end -->`），GitHub Release 页面直出完整双语日志；
  - `appcast.xml` 目标 `<item>` 按序输出 3 个显式声明 `xml:lang` 的 `<description>`：`en`、`zh-Hans`、`zh-Hant`（`zh-Hant` 直接复用简体中文 HTML），由 Sparkle 跟随 macOS 系统环境语言自动选择，不修改 Easydict 客户端代码；
  - 兼容历史单语 `changelog/<version>.md`（`2.22.0`–`2.27.0`），并在新版本 `step_preflight_release` 强制双语格式与 EN/ZH PR/commit 链接集合一致；
  - 将 `changelog/2.28.0.md` 改造为双语格式，运行只读 `sync-notes 2.28.0` 预览与校验（不执行 `--execute`，不写远端）。
- 允许修改路径：
  - `.agents/skills/release-easydict/`
  - `changelog/README.md`
  - `changelog/2.28.0.md`
  - `docs/releases/easydict.md`
  - `docs/exec-plans/`
  - `docs/histories/`
- 同任务 history：`docs/histories/2026-12/2026-12-07-bilingual-release-notes.md`
- 用户限制：
  - 仅修改 Easydict（不改 KeepFind、Scoco）；
  - GitHub Release 先英文后中文；
  - `zh-Hant` 直接复用简体中文文案；
  - Sparkle 跟随 macOS 系统环境语言，不改客户端 Swift/ObjC 代码；
  - 不执行 `sync-notes 2.28.0 --execute` 或 `git push`。
- 非目标：
  - 不修改历史已发布版本 `2.22.0`–`2.27.0` 的日志；
  - 不修改 Easydict App 源码。
- 验收标准：
  - 发布技能全部单元测试通过；
  - 真实 `generate_appcast` 在含 3 个 `<description xml:lang="...">` 的 `appcast.xml` 上生成后续版本时通过 `validate_appcast`；
  - 本地 HTTP feed + 真机 Easydict Sparkle 更新窗口在 `zh-Hans`、`zh-Hant`、`en`、`ja` 四种系统环境下显示正确且无 `SULogLevelError`；
  - `sync-notes 2.28.0` 预览通过且仅产生本地预期 diff；
  - `review` 审查通过并完成归档与本地提交。

## 工作计划

1. 对齐 `bilingual_release_notes` 分支基线至最新本地 `dev`（`1e5418bb0`），创建执行计划。
2. 改造 `release_pkg/notes_sync.py`：新增双语区块解析与严格校验、多语言渲染与 `notes_metadata` 摘要、双语 PR/commit 审计与一致性校验、`sync-notes` 多 description 候选生成与预览/校验逻辑。
3. 改造 `release_pkg/appcast.py` 与 `release_pkg/lifecycle.py`：提供共享的 `read_item_descriptions` / `replace_item_descriptions` / `canonical_item_without_descriptions` XML 辅助函数，写入并校验 `xml:lang="en|zh-Hans|zh-Hant"`，并在新版本 `step_preflight_release` 强制双语格式。
4. 更新 `changelog/README.md`、`SKILL.md`、`references/release-workflow.md` 与 `docs/releases/easydict.md`。
5. 将 `changelog/2.28.0.md` 改写为双语日志，执行校验与 `sync-notes 2.28.0` 只读预览。
6. 补充并运行全部单元测试、真实 `generate_appcast` 跨版本回归测试、Sparkle 更新弹窗多语言真机实测与截图验证。
7. 执行 `review` 审查、归档计划、补写 history 并创建本地提交。

## 风险与决策

- **风险 1：`xml:lang` 命名空间序列化差异**：Python `ElementTree` 使用 `{http://www.w3.org/XML/1998/namespace}lang`，`serialize_appcast` 可直接输出标准 `xml:lang="..."`。
- **风险 2：Sparkle 多节点混合无属性 `<description>`**：`SUAppcast.m` 规定多 `<description>` 节点必须全部显式带 `xml:lang`，否则触发 `SULogLevelError`；已在 `replace_item_descriptions` 与 `validate_appcast` 中强制约束。
- **风险 3：`zh` 在 Apple 平台不能匹配繁体中文**：实测必须同时生成 `zh-Hans` 与 `zh-Hant`（以及首位回退 `en`）。
- **风险 4：`generate_appcast` 对旧条目多 `<description xml:lang>` 的保留性**：已用 Sparkle 2.10.1 真实 `generate_appcast` 实测跨版本生成并通过 `validate_appcast`。
- **附注：`2.28.0` 现有线上差异**：实时 GitHub Release `2.28.0` 正文末尾包含 2 张不在 `dev` 仓库中的截图 `<img>`，且原英文正文中的 `[commit](...).` 格式与 `dev` 新版 `validate-pr-policy` 正则不兼容（`sync-notes 2.28.0` 预览不受影响）。

## 进度

- [x] 对齐分支至 `dev`（`1e5418bb0`）并创建执行计划。
- [x] 改造 `notes_sync.py`、`appcast.py`、`lifecycle.py`。
- [x] 更新 Skill 与文档。
- [x] 改造 `changelog/2.28.0.md` 并运行 `sync-notes 2.28.0` 预览。
- [x] 完成单测、`generate_appcast` 实测、Sparkle 真机弹窗截图验证。
- [x] 完成 `review`、归档计划、记录 history 与本地提交。

## 验证

- **单元测试与脚本检查**（使用隔离 `Markdown==3.8.1` venv）：
  - `run_fast.py`：54 项测试全部通过（`Ran 54 tests in 3.997s`, `OK`）。
  - Python 语法编译检查（`.agents/skills/release-easydict/**/*.py`）、Bash 语法检查（`scripts/*.sh`）、`asc-workflow.json` JSON 校验与 `git diff --check` 全部通过。
- **真实 `generate_appcast` 跨版本回归实测**：
  - 使用 Sparkle 2.10.1 `generate_appcast` 在含 3 个 `<description xml:lang="en|zh-Hans|zh-Hant">` 的 `2.28.0` 条目上生成 `2.29.0`（build 72）候选 appcast，经 `set_release_notes_link`、`promote_previous_beta`、`xmllint --noout` 与 `validate_appcast` 验证通过（`ROUNDTRIP_VALIDATE_OK`）。
- **Sparkle 更新弹窗真机实测**（本地 HTTP feed + Sparkle 2.10.1 `SPUStandardUpdaterController` 隔离验证应用，基于真实 `changelog/2.28.0.md` 与 `appcast.xml`）：
  - `zh-Hans` → 弹窗显示简体中文日志，无 `SULogLevelError`；
  - `zh-Hant` → 弹窗显示简体中文日志（`zh-Hant` 复用简体文案），无 `SULogLevelError`；
  - `en` → 弹窗显示英文日志，无 `SULogLevelError`；
  - `ja` → 弹窗回退显示英文日志，无 `SULogLevelError`。
- **`2.28.0` 校验与 `sync-notes` 只读预览**：
  - `release_notes.py validate --file changelog/2.28.0.md --version 2.28.0 --require-bilingual` 通过；
  - 在隔离临时克隆中对真实 GitHub `tisfeng/Easydict` 运行 `release-easydict.sh sync-notes 2.28.0`（只读预览）通过：`release_update_required: true`，`main`/`dev` `appcast_update_required: true`，`appcast_languages_before: ["default"]` → `appcast_languages_after: ["en", "zh-Hans", "zh-Hant"]`。

## 完成条件

- 上述验收标准全部满足并留下可追溯验证记录；
- `review` 无未处理的阻断/重要问题；
- 本计划已更新进度与验证并归档至 `docs/exec-plans/completed/2026-12/`。
