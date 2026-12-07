## 2026-12-06 | 任务：发布技能 100x 统一与瘦身重构

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-06-release-skill-100x-unification.md)、[发布规范与工具说明](../../releases/easydict.md)

### 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

将此前落在本地 `dev` 的 4 笔发布技能改造提交洁净迁移至独立分支 `publish_skill_refactor`；在此基础上，在不破坏任何真实发布功能、`asc workflow` 检查点、外部调用契约或 fail-closed 安全闸门的前提下，将 `.agents/skills/release-easydict/` 总行数压减至少一半，并大幅加速全量离线单元测试。

### 变更

- **Git 分支洁净迁移**：将原落在本地 `dev` 的 4 笔发布技能改造迁移到 `publish_skill_refactor`（保留 `dev` 上既有提交与 `maintainer-inbox` 基线，未向远端推送）。
- **核心架构统一至 Python 包**：
  - 将内部 20 个旧 `.sh` / 独立 CLI 脚本与 Bash FD-IPC 胶水统一收敛为 `.agents/skills/release-easydict/scripts/release.py` 调度入口与 `scripts/release_pkg/` 包（`core.py`、`locks.py`、`manifest.py`、`build_cache.py`、`package_notary.py`、`appcast.py`、`github_verify.py`、`git_flow.py`、`lifecycle.py`、`notes_sync.py`、`issues.py`）。
  - 保留对外兼容入口：`release-easydict.sh`、可 `source` 的 `release-auth.sh`（macOS Bash 3.2 兼容，暴露 `validate_release_credential`、`configure_release_auth`、`configure_sparkle_signing`）、以及 `release_notes.py`、`release_content.py`、`release_issues.py` 薄 shim。
  - 更新 `.agents/skills/release-easydict/scripts/asc-workflow.json` 全部 32 个检查点至 `python3 ./.agents/skills/release-easydict/scripts/release.py step <name>`，并在 `verify_local_release` 与 `verify_public_release_assets` 中启用有界只读并发。
- **测试体系加速与真实性保持**：
  - 修复原测试中 15 秒空睡并合并冗余夹具为 `tests/helpers.py`（进程级缓存 Ed25519 密钥对、预热模板仓库、`commit_remote_branch` 无工作树直接提交），在 `core.py` 中实现纯 Python 分支校验、loose/packed ref 读取、`is_ancestor` 短路、`remote_refs` 批处理与 OpenSSL `-rawin` 探针缓存；补充并行分片 runner `tests/run_fast.py`。
  - `.agents/skills/release-easydict/` 全量 37 个文件从 **23,160 行（49 文件）** 降至 **11,577 行（-50.0%，≤ 11,580 预算）**；同时保留真实 Git、`fcntl.flock` 与 Ed25519 集成验证。
- **交叉审查与文档同步**：
  - 基于 2 轮独立只读 Codex 交叉审查并经逐条代码与 `asc workflow run --help` 实测分诊，修复了 `asc` CLI 位置参数/校验/`--progress-file` 与持久日志保存、`fetch_release_snapshot_optional` 404 区分、`preflight_publish` 嵌套锁与前置 beta 预检、`timed_step`/`capture`/构建缓存/公证/`sync-notes` 的 `stage`+`global` 锁 FD 传播、`--dry-run` 与 redraft 对 `attempt.env` 及 `replacement/` 的保护、`resume` 后置 `complete()` 与 `RELEASE_RUN_MODE=resume`、严格 `EASYDICT_RELEASE_ASC_CONFIG` 校验与默认仓根/工作目录绑定、历史 appcast 非自比对校验、以及 `PUBLISH_LOCAL_DEV_UPDATE_MODE` 键统一、`--slurp` 分页与 beta 晋升观测通道等缺陷；核实保留 `notes_sync.py` `main_in_dev` 原有隔离行为与 `test_release_notes.py` `unpushed_head` 断言。
  - 同步更新 `.agents/skills/release-easydict/SKILL.md`、`references/issue-followup-policy.md`、`references/release-workflow.md`、`docs/releases/easydict.md`。

### 设计意图

跨语言桥接（Bash + 98 处 `python3` 调用 + 内联 heredoc + 多重进程嵌套）既是行数膨胀的主要来源，也是测试缓慢与并发锁上下文割裂的根因。将其收敛为单一 Python 包并将进程间文本通信改为 `ReleaseContext` + 内核 `flock` FD 传递，在保持 `asc workflow` 声明式断点编排、全部 fail-closed 安全护栏与外部 CLI/`source` 接口不变的同时，实现了超 50% 代码瘦身与数量级测试加速。

### 验证

- `.agents/skills/release-easydict/` 行数统计：`11,577` 行（37 个文件，较基线 `23,160` 行缩减 `50.0%`，`≤ 11,580` 预算通过）
- `python3 -m py_compile`（`scripts/*.py`、`scripts/release_pkg/*.py`、`tests/*.py`）：通过
- `/bin/bash -n .agents/skills/release-easydict/scripts/*.sh`：通过
- `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：返回 `{"valid":true}`
- `asc workflow run --pretty --file .agents/skills/release-easydict/scripts/asc-workflow.json --dry-run prepare VERSION:9.9.9 CHANNEL:beta BUILD_NUMBER: DRAFT_MODE:normal FORCE_CLEAN:0`：通过（真实 `asc` CLI 语法验证通过）
- `CLI --help` 冒烟（`release-easydict.sh`、`release.py`、`release_notes.py`、`release_content.py`、`release_issues.py`）与 `release-auth.sh` 函数导出检查：通过
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py'`：`Ran 52 tests in 15.672s`（`OK`，较基线 `162.30s` 提速 `10.4x`）
- `python3 .agents/skills/release-easydict/tests/run_fast.py`：`Ran 52 tests in 5.497s`（`OK`，较基线 `162.30s` 提速 `29.5x`）
- Markdown 相对链接/锚点/无本机绝对路径检查与 `git diff --check`：通过

### 受影响文件

- `.agents/skills/release-easydict/**`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-release-skill-100x-unification.md`
- `docs/histories/2026-12/2026-12-06-release-skill-100x-unification.md`

### 后续事项

- None
