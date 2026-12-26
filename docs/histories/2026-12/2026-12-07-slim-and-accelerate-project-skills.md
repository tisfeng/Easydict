## 2026-12-07 | 任务：精简并加速项目专属技能（maintainer-inbox 与 release-easydict）

**Links:** [发布规范与工具说明](../../../.agents/skills/release-easydict/references/release-workflow.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

全面梳理并优化项目专属技能 `maintainer-inbox` 与 `release-easydict`，去除过度防御性复杂度，在不触碰外部依赖 Skill 和不破坏核心安全功能的前提下，显著提升执行速度并将代码量削减一半以上。

### 变更

- **重构 `maintainer-inbox`（[inbox.py](../../../.agents/skills/maintainer-inbox/scripts/inbox.py)、[SKILL.md](../../../.agents/skills/maintainer-inbox/SKILL.md) 及测试与参考文档）**：
  - 用规范化 SQLite 表（`items`、`decisions`、`updates`、`actions`、`kv` + `WAL` + 预计算 `search_text`）替代全库 JSON KV 扫表，并保留旧 `records` 表无损自动迁移及首次建表/迁移 `flock` 序列化。
  - 用持久 Keep-Alive `HTTPSConnection` 与 `issueOrPullRequest` GraphQL 别名批处理（`fetch_many`）及增量 `sync` 替代串行 `gh` 子进程；严格限制仅对幂等读请求（`GET` / `/graphql`）重试并拒绝非 2xx 响应，修复失败复合关闭恢复与 `receipt` 回填。
  - 按方案移除 Codex Desktop `chat` 命令及 `references/chats.md`，精简 `SKILL.md` 与 `references/{daily,triage}.md`。
- **重构 `release-easydict`（[scripts/](../../../.agents/skills/release-easydict/scripts/)、[references/](../../../.agents/skills/release-easydict/references/)、[tests/](../../../.agents/skills/release-easydict/tests/)）**：
  - 将 11 个分散模块及 `asc-workflow.json` 收敛为 6 个内聚模块（`core`、`notes`、`build`、`git_appcast`、`github`、`issues`）与进程内状态机（`.tmp/release/<version>/state.json`），支持 `issue-followup` 子命令、`resume <run-id>` 断点续跑、中英文双语与可选 `shared` 媒体区块（`en`/`zh-Hans`/`zh-Hant` 多 `<description xml:lang=...>`）以及 `fixed in next release` 手动标记 Issue 跟进。
  - 实现零依赖标准库 Markdown → HTML5 渲染器，移除 `Python-Markdown==3.8.1`（`requirements.txt`）；同步更新 [docs/changelog/README.md](../../../docs/changelog/README.md)。
  - 保留 App 与 DMG 双公证、macOS 扩展 ACL 检查及构建缓存 `build-cache` 锁，并行执行「Sparkle ZIP + 候选 appcast」与「DMG 打包 + DMG 公证」，并修复共享状态线程安全、签名锁与 Worktree merge 回退问题。
  - 增加 `git merge-tree --write-tree` 免检出快速合并（冲突自动回退 worktree）与 Git plumbing `sync-notes`（兼容 linked worktree `GIT_INDEX_FILE` 临时目录）。
  - 精简 `docs/releases/easydict.md`、`SKILL.md` 及 `references/*.md`，重构为 6 个领域测试文件。

### 设计意图

采用进程内状态机（1A）、零依赖标准库渲染（2A）、移除 `chat` 子系统（3A）及双公证前提下并行 ZIP/Appcast 与 DMG（4A），在消除多进程冷启动与过度锁开销的同时，完整保留凭证权限、防重提交、fail-closed 发布校验、schema v3 Issue 跟进和外部依赖隔离边界。

### 验证

- `python3 -m unittest discover -s .agents/skills/maintainer-inbox/tests -p 'test_*.py' -v`：6 个测试通过。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：12 个测试通过。
- `python3 -m py_compile` 与 `/bin/bash -n` 全量语法检查、CLI `--help`、`release-easydict.sh release 9.9.9 --dry-run`（无 `.tmp` 残留）、`docs/changelog/2.22.0.md`–`2.27.0.md` 及 `2.28.1.md`（含双语 `en`/`zh` 与 `shared` 截图区块）与 `appcast.xml` `<description>` 字节级对比均通过。
- 真实 `inbox.sqlite3` 临时副本基准：首次带迁移 `search OCR` 97.46ms，热查询 `search OCR` 55.96ms、`list --queue` 62.64ms、`list --daily` 59.60ms。
- 代码规模校验：两套技能非 `__pycache__` 总行数为 **5,909 行**（`maintainer-inbox` 1,329 行 + `release-easydict` 4,580 行，较基线 13,450 行削减 56.1%）；`skills-lock.json` 与受管外部技能零变更；Markdown 相对链接/锚点与 `git diff --check` 全部通过。

### 受影响文件

- `.agents/skills/maintainer-inbox/**`（删除 `references/chats.md`；精简脚本、文档与测试）
- `.agents/skills/release-easydict/**`（删除 `scripts/asc-workflow.json`、`scripts/requirements.txt`、`tests/run_fast.py` 及旧拆分模块/测试；合并为 6 模块 + 6 测试文件并精简文档）
- `docs/releases/easydict.md`
- `docs/changelog/README.md`
- `docs/histories/2026-12/2026-12-07-slim-and-accelerate-project-skills.md`

### 后续事项

- None
