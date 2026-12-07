## 2026-12-06 | 任务：完成发布技能 Phase 2 并发锁、同步重做、状态机与内容/Issue 边界加固

**Links:** [Phase 2 Exec Plan](../../exec-plans/completed/2026-12/2026-12-06-release-skill-phase2-hardening.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按已与 Codex 交叉协商达成的三阶段计划继续推进并完成 `release-easydict` 应用发布技能 **Phase 2**，解决所有并发锁、同步状态机、发布与恢复边界以及审查中发现的问题，充分验证并达成审查共识后归档交付。

### 变更

- 进程级互斥锁与统一 `EXIT` 清理分发（`F03`、`F14`）：
  - 新增 `release_lock.py`，并在 `release-common.sh`、`release-easydict.sh`、`release-github.sh`、`release-redraft.sh` 等全部读写入口接入内核 `flock` 双锁机制（`version.lock` + `stage.lock`）、`<version>.owner.json` 所有权校验、跨版本全局发布锁 `publish-global.lock` 与 `active-publication.json`，以及统一 `EXIT` 清理分发器（含 Bash 3.2 `{ exec 6>&-; }` / `{ exec 8>&-; }` 安全关流修复）。
- 已发布说明的全远程重算同步（`F05` 完整版、`F16`）：
  - 重做 `release-notes-sync.py`，从本地版本 `changelog/<version>.md`、已发布 GitHub Release 正文与远端 commit SHA 不可变读取 `appcast.xml` 并校对 blob SHA，基于纯远端 seed 构建 `main`/`dev` 更新，引入 journal 驱动崩溃恢复、temp+`fsync`+`os.link` 原子预览生成，以及 PATCH 前对远端 `main`/`dev` 的无条件重检与 `KNOWN_STATUSES` 严格约束。
- Publish / Draft / Resume / Cleanup 状态机与工具解耦（`F10–F13`、`F15`、`M03` appcast 解耦）：
  - 新增 `release_manifest.py`，持久化不可变启动 manifest、`attempt.env` 与每 workflow 临时启动记录（`asc/launches/<version>-<workflow_stem>.json`），支持 `recover-launch`、`resume`/`completion`/`cleanup` 全参数与仓库校验、`deletion_inventory` + `deleting_asc` 崩溃安全清理（`release-cleanup.py`、`release-completion.py`）。
  - 加固 `release-publish-git.sh` 与 `release-branch-sync.sh`：加入 PATCH 前 `verify-baseline` 检查（冻结 `main`/`dev`/release 分支/Tag OID 与 `appcast.xml` 权限 `100644`）、在 `release-appcast.sh` `install_candidate` 将 `appcast.xml` 从历史 `100755` 规范化为 `100644`、通过 `release-common.sh` `release_verify_appcast_file_mode` 统一拦截异常权限、使用 NUL 分隔 `--no-renames` allowlist 与 `(mode, oid)` 树条目校验，并支持隔离式 `dev-sync` 冲突恢复与 `dev-sync.env` 断点恢复。
  - 更新 `release-common.sh` 与 `release-build.sh`：为 staged Sparkle 工具写入 `.staged-commit` 来源标记并执行 Phase 2 fail-closed 校验，同时保留未触发 Phase 2 暂存时对旧版 DerivedData 回退路径的兼容。
- 发布内容与 Issue 跟进边界加固（`F17–F20`）：
  - `release_content.py` 增加全部 commit URL 祖先归属校验与仓库绑定；`release_issues.py` 实现分页评论/事件抓取、受信任标记作者与 `recorded_comment_id` 终审复核、精确 Tag URL 与候选 `release_id` 来源校验，以及 `close_before_event_id` 整数游标与旧版同秒 UTC 歧义 fail-closed 拦截。
- 文档同步与测试矩阵（`M05` + 10 轮审计回归）：
  - 同步更新 `references/release-workflow.md`、`references/issue-followup.md` 与 `docs/releases/easydict.md`。
  - 新增 `test_release_phase2_resilience.py` 并更新 `test_release_git_flow.py`、`test_release_github_notes.py`、`test_release_issues.py`、`test_release_performance.py`、`test_release_redraft.py`，总测试扩充至 125 项。

### 设计意图

Phase 2 将原先依赖临时 env 文件与进程内乐观检查的多阶段发布脚本升级为具备内核 `flock` 所有权校验、不可变 manifest、journal 恢复、纯远端基线校对与全证据链约束的状态机；同时严格维持既有外部 CLI 与 Phase 1 行为契约，不提前引入 Phase 3 的公共模块大重构或构建缓存指纹收缩。

### 验证

- `/bin/bash -n`（Bash 3.2）与 `bash -n` 检查 `.agents/skills/release-easydict/scripts/*.sh`：全部通过（exit 0）。
- `python3` `py_compile` 检查 `.agents/skills/release-easydict/**/*.py`：通过（`py_compile OK`）。
- `jq .` 与 `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：通过（`{"valid":true}`）。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：`Ran 125 tests in 203.085s — OK`（0 失败、0 错误、0 跳过）。
- `git diff --check`、机器本地绝对路径扫描与文档相对链接校验：全部通过。
- 独立只读 Codex 交叉审查（`codex_da4d4eb81377628c`）：10 轮审查并修复全部发现后，第 10 轮终验确认 `0 P0 / 0 P1 / 0 P2 / 0 P3`。

### 受影响文件

- `.agents/skills/release-easydict/references/issue-followup.md`
- `.agents/skills/release-easydict/references/release-workflow.md`
- `.agents/skills/release-easydict/scripts/release-appcast.sh`
- `.agents/skills/release-easydict/scripts/release-branch-sync.sh`
- `.agents/skills/release-easydict/scripts/release-build.sh`
- `.agents/skills/release-easydict/scripts/release-cleanup.py`
- `.agents/skills/release-easydict/scripts/release-common.sh`
- `.agents/skills/release-easydict/scripts/release-completion.py`
- `.agents/skills/release-easydict/scripts/release-easydict.sh`
- `.agents/skills/release-easydict/scripts/release-github.sh`
- `.agents/skills/release-easydict/scripts/release-notes-sync.py`
- `.agents/skills/release-easydict/scripts/release-preflight.sh`
- `.agents/skills/release-easydict/scripts/release-publish-git.sh`
- `.agents/skills/release-easydict/scripts/release-redraft-git.sh`
- `.agents/skills/release-easydict/scripts/release-redraft.sh`
- `.agents/skills/release-easydict/scripts/release-verify.sh`
- `.agents/skills/release-easydict/scripts/release_content.py`
- `.agents/skills/release-easydict/scripts/release_issues.py`
- `.agents/skills/release-easydict/scripts/release_lock.py`
- `.agents/skills/release-easydict/scripts/release_manifest.py`
- `.agents/skills/release-easydict/tests/test_release_git_flow.py`
- `.agents/skills/release-easydict/tests/test_release_github_notes.py`
- `.agents/skills/release-easydict/tests/test_release_issues.py`
- `.agents/skills/release-easydict/tests/test_release_performance.py`
- `.agents/skills/release-easydict/tests/test_release_phase2_resilience.py`
- `.agents/skills/release-easydict/tests/test_release_redraft.py`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-release-skill-phase2-hardening.md`
- `docs/histories/2026-12/2026-12-06-release-skill-phase2-hardening.md`

### 后续事项

- Phase 3 专项（`M02` Python 公共模块去重、`M03` 编译缓存指纹收缩与 DerivedData LRU 清理、`M04` 公证状态轮询收敛与 CAS 复用率统计）待用户确认是否继续推进。
