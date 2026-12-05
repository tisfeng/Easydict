## 2026-12-06 | 任务：完成发布技能 Phase 1 安全加固、文档收敛与交叉审查协作规范落盘

**Links:** [Phase 1 Exec Plan](../../exec-plans/completed/2026-12/2026-12-06-release-skill-phase1-hardening.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

批准将“方案规划与审查印证的交叉协商流程”写入全局规则（`~/.gemini/GEMINI.md`），并按与 Codex 交叉协商达成的统一方案先行落地 `release-easydict` 应用发布技能 **Phase 1** 全部改进，完成后汇报验收结果。

### 变更

- 全局规则（仓库外）：在 `~/.gemini/GEMINI.md` 追加“方案规划与审查印证的交叉协商流程”条款。
- 安全与流程脚本加固：
  - `release-redraft-git.sh`（`F01`）：移除 `--force-with-lease` 推送 refspec 前的 `+` 强制前缀并改为精确 OID 源。
  - `release-github.sh`（`F02`、`A4`、`M04`）：合并为单次 `gh release view --json` 快照，通过 Python 直接校验 Release 标题严格等于 `<version>`、冻结 notes 哈希及正文、`state/size/contentType/digest`，在发布 PATCH 前复验 `release_verify_frozen_publish_appcast`（防 `asc --resume` 绕过），改用已校验 `databaseId` 执行 REST `PATCH`，并用统一 `EXIT` trap 保留失败 timing 记录。
  - `release-appcast.py` / `release-appcast.sh` / `release-verify.sh` / `release-preflight.sh`（`F04`、`A5`、`F06`）：从 ZIP 内 `Easydict.app/Contents/Info.plist` 动态读取 `LSMinimumSystemVersion` 与 `SUPublicEDKey`，以 OpenSSL `pkeyutl -verify -rawin` 真实密码学验签并强制校验 `--expected-public-key`；`release_expected_sparkle_public_key` 严格只读远端 `main` 或显式覆盖值；Publish 前后校验 `DRAFT_APPCAST_COMMIT:appcast.xml`；修复 `/bin/bash` 3.2 空数组展开。
  - `release-notes-sync.py` / `release-common.sh` / `release-preflight.sh` / 写入脚本（`F05` 最小守卫、`F08/A3`）：URL 助手从 `RELEASE_REPOSITORY` 与 `RELEASE_MAIN_BRANCH` 推导；严限远端为 GitHub HTTPS/SSH（拒绝 `file://`、多 push URL 旁路与 worktree override），并在写入步骤及 `publish` 阶段重检；`sync-notes --execute` 写入前拒绝本地 `dev` 领先远端 `dev` 的未推提交。
  - `release-common.sh` / `release-branch-sync.sh` / `release-publish-git.sh` / `release-verify.sh` / `release-cleanup.py`（`F07+A2`、`F09`）：全面捕获 `git status`/`ls-remote` 退出码并加 `--untracked-files=all` 与 `worktree remove -c status.showUntrackedFiles=all`；同时校验 Tag 对象 OID 与 peeled commit 且禁止强覆盖本地 Tag；合并 `asc xcode version view` JSON 读取并清除死代码与重复 `worktree_path_is_registered`（`M01`、`M02`）。
  - `release_content.py`（`B1`、`M01`）：收紧 Release 标题校验为严格 `<version>`，清除遗留标题规则与冗余变量；同步清理 `release_issues.py` 未使用 `marker` 局部变量。
- 文档单一职责与准确性收敛（`D01–D03`、`B1`、`B2`）：更新 `SKILL.md`、`references/release-workflow.md`、`references/issue-followup.md` 与 `docs/releases/easydict.md`。
- 测试更新与回归覆盖：升级并扩展 7 个测试文件中的 95 项单元测试，覆盖真实 Ed25519 验签、动态系统版本、lease 并发注入、多/恶意 pushurl、`/bin/bash` 3.2 空数组、`DRAFT_APPCAST_COMMIT` 漂移、Tag OID 不一致、标题尾随制表符及失败 timing 留存等场景。

### 设计意图

严格将改动收敛在 Phase 1（零状态文件 schema 破坏迁移、不提前引入 Phase 2 锁架构重写或 Phase 3 Python 大重构），但通过与 Codex 三轮只读交叉复核，把所有与 Phase 1 相关的认证/签名/Git 写路径竞态与简历恢复（resume）旁路一并封堵，确保 `prepare`、`draft`、`publish` 与中断恢复处于同一安全基线。

### 验证

- `for f in .agents/skills/release-easydict/scripts/*.sh; do /bin/bash -n "$f" && bash -n "$f" || exit 1; done`：全部通过（exit 0）。
- Python 内存 `compile()` 遍历 `.agents/skills/release-easydict/**/*.py`：通过（`PY_COMPILE_OK`）。
- `jq -es 'length == 1'` 与 `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：通过（`{"valid":true}`）。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：`Ran 95 tests in 47.212s — OK`。
- 文档相对链接与章节锚点校验 + `git diff --check`：全部通过（`DOCS_LINKS_OK`）。
- 只读 Codex 独立复核（`sessionId: codex_9765fe89632b0ac8`）：历经 3 轮评审，确认无剩余 P0/P1/P2 finding，且独立跑通全部 95 项单测与静态校验。

### 受影响文件

- `.agents/skills/release-easydict/SKILL.md`
- `.agents/skills/release-easydict/references/release-workflow.md`
- `.agents/skills/release-easydict/references/issue-followup.md`
- `.agents/skills/release-easydict/scripts/release-appcast.py`
- `.agents/skills/release-easydict/scripts/release-appcast.sh`
- `.agents/skills/release-easydict/scripts/release-auth.sh`
- `.agents/skills/release-easydict/scripts/release-branch-sync.sh`
- `.agents/skills/release-easydict/scripts/release-build.sh`
- `.agents/skills/release-easydict/scripts/release-cleanup.py`
- `.agents/skills/release-easydict/scripts/release-common.sh`
- `.agents/skills/release-easydict/scripts/release-github.sh`
- `.agents/skills/release-easydict/scripts/release-notes-sync.py`
- `.agents/skills/release-easydict/scripts/release-preflight.sh`
- `.agents/skills/release-easydict/scripts/release-publish-git.sh`
- `.agents/skills/release-easydict/scripts/release-redraft-git.sh`
- `.agents/skills/release-easydict/scripts/release-redraft.sh`
- `.agents/skills/release-easydict/scripts/release-verify.sh`
- `.agents/skills/release-easydict/scripts/release_content.py`
- `.agents/skills/release-easydict/scripts/release_issues.py`
- `.agents/skills/release-easydict/tests/test_release_appcast.py`
- `.agents/skills/release-easydict/tests/test_release_content.py`
- `.agents/skills/release-easydict/tests/test_release_git_flow.py`
- `.agents/skills/release-easydict/tests/test_release_github_notes.py`
- `.agents/skills/release-easydict/tests/test_release_notes_sync.py`
- `.agents/skills/release-easydict/tests/test_release_performance.py`
- `.agents/skills/release-easydict/tests/test_release_redraft.py`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-release-skill-phase1-hardening.md`
- `docs/histories/2026-12/2026-12-06-release-skill-phase1-hardening.md`

### 后续事项

- 待用户确认何时推进 Phase 2（状态机原子性、`release.env`/锁并发、`sync-notes` 全远端基准重写）与 Phase 3（Python 公共模块抽取与 CAS 复用率统计）。
