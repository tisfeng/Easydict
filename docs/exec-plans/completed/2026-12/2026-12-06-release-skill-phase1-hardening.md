# Phase 1 加固：`release-easydict` 发布技能安全修复与文档收敛

- 状态：completed
- 创建日期：2026-12-06
- 完成日期：2026-12-06
- 负责人：Antigravity
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

对 `.agents/skills/release-easydict/` 及 [`docs/releases/easydict.md`](../../../releases/easydict.md) 进行全量独立审查并与 Codex（`read-only`）两轮交叉协商后，确认当前发布技能存在若干高风险安全缺陷、Shell 运行期隐患及文档重复/漂移问题。双方达成一致并分为 3 个 Phase 推进；本计划执行**Phase 1**，聚焦零行为迁移风险的即时安全修复、Shell 兼容加固、B1 标题收敛、死代码清理与 5 份文档单一职责整理。

## 目标与范围

- 目标结果：完成统一方案 Phase 1 全部代码、文档与回归测试落地，并通过全量单元测试、Bash 3.2 语法校验及 Codex 交叉审查。
- 允许修改路径：
  - `.agents/skills/release-easydict/**`
  - `docs/releases/easydict.md`
  - `docs/exec-plans/**`
  - `docs/histories/**`
- 同任务 history：`docs/histories/2026-12/2026-12-06-release-skill-phase1-hardening.md`
- 用户限制：先只落地 Phase 1；不得执行 `git push`、创建 PR 或修改远端已发布 Release。
- 非目标：Phase 2 锁机制/`release.env` 原子化/`sync-notes` 全远程重算（`F03/F10–F20/M05`）与 Phase 3 Python 去重/`CAS` 复用率专项（`M02 Python/M03/M04 notary`）不在本任务范围内。
- 验收标准：
  - Phase 1 全量修复项（`F01`、`F02+A4+M04`、`F04+A5`、`F05 最小守卫`、`F06`、`F07+A2`、`F08/A3`、`F09`、`B1`、`M01`、`M02 Shell 去重`、`D01–D03+B2`）全部落实并有针对性回归测试；
  - `/bin/bash -n` 与 `bash -n`、`python3` 编译、`asc workflow validate`、`unittest discover` 100% 通过；
  - 完成独立 Codex 交叉审查并达成一致后创建本地提交。

## 工作计划

1. 创建活动执行计划并落盘 Phase 1 代码修复：
   - `release-common.sh`：环境变量 URL 推导（`F08/A3`）、工作树状态/远端 ref/Xcode 版本/Sparkle 公钥与严格 remote URL 公共 helper（`F04`、`F07`、`F08`、`M02`、`M04`）、规范化 `release-auth.sh` library header；
   - `release-preflight.sh` & `release-build.sh`：校验全部 remote fetch/push URL（仅允许 GitHub HTTPS/SSH）及支持 `-rawin` 的 OpenSSL，在 `validate_publish` 阶段复用 `release_verify_frozen_publish_appcast` 对 `DRAFT_APPCAST_COMMIT:appcast.xml` 执行与 staged 候选一致性和 Ed25519 密码学验签检查（`F04`、`F08`），合并 `asc xcode version view` 调用（`M04`）；
   - `release-redraft-git.sh`：移除 refspec `+` 前缀并传精确 OID（`F01`），在推送 worktree 重检 remote URL（`F08`），复用公共 helper 并检查 `git status` 退出码（`F07`、`M01`、`M02`）；
   - `release-branch-sync.sh`：移除死函数 `verify_remote_ancestry` 与重复 helper，`git status` 补 `--untracked-files=all` 与退出码检查，`worktree remove` 显式加 `-c status.showUntrackedFiles=all`，在写入/推送 worktree 重检 remote URL（`F07+A2`、`F08`、`M01`、`M02`）；
   - `release-publish-git.sh` & `release-verify.sh` & `release-cleanup.py`：同时校验 Tag 对象 OID 与 peeled commit（`F09`），移除 `release-verify.sh` 强覆盖本地 Tag 的 fetch 并强制读取 `draft-refs.env`（`F09`），修复 `/bin/bash` 空数组展开（`F06`），传 `--expected-public-key`（`F04`），重检 remote URL（`F08`），`cleanup` 增加退出码校验与 `-c status.showUntrackedFiles=all`（`F07+A2`）；
   - `release-github.sh`：单次 `gh release view --json` 快照、Python 直接校验 `name == version`/布尔状态、`|| return 1` 显式传播错误码、发布前执行 `release_verify_frozen_publish_appcast` 与制品 `state/size/contentType/digest` 检查、按已校验 `databaseId` 通过 REST `PATCH` 发布，并用统一退出 trap 保留失败 timing（`F02+A4+M04`）；
   - `release-appcast.py` & `release-appcast.sh`：从 ZIP 内 `Easydict.app/Contents/Info.plist` 动态读取 `LSMinimumSystemVersion` 与 `SUPublicEDKey`，用 OpenSSL `pkeyutl -verify -rawin` 真实校验 Ed25519 签名并强制校验 `--expected-public-key`（`F04+A5`），修复 `/bin/bash` 空数组展开（`F06`）；
   - `release-notes-sync.py`：校验全部 `origin` fetch/push URL 且仅允许 GitHub HTTPS/SSH（`F08`），在 `--execute` 写远端前拒绝本地 `dev` 领先远端 `dev` 的未推提交（`F05` 最小守卫）；
   - `release_content.py` & `release_issues.py`：收紧 Release 标题仅允许 `<version>`（`B1`）并清理未使用变量/旧逻辑（`M01`）。
2. 收敛 4 份相关文档职责与一致性（`D01–D03`、`B1`、`B2`）：`SKILL.md`、`references/release-workflow.md`、`references/issue-followup.md`、`docs/releases/easydict.md`。
3. 更新并新增 Phase 1 回归测试（`test_release_appcast.py`、`test_release_content.py`、`test_release_github_notes.py`、`test_release_redraft.py`、`test_release_notes_sync.py`、`test_release_git_flow.py`、`test_release_performance.py`）。
4. 运行全量校验、执行自审与只读 Codex 交叉审查、修复所有 P1/P2/P3 发现后归档计划、写 history 并创建本地 Git 提交。

## 风险与决策

- **macOS `/bin/bash` 3.2.57 兼容**：严禁在 `set -u` 下直接展开可能为空的数组（`"${arr[@]}"`），统一采用 `${arr[@]+"${arr[@]}"}`；同时在 `/bin/bash -n` 与 `/bin/bash` 运行时测试验证。
- **macOS 系统 OpenSSL 为 LibreSSL 3.3.6（不支持 `pkeyutl -rawin`）**：优先探测 Homebrew OpenSSL（`/opt/homebrew/bin/openssl`、`/opt/homebrew/opt/openssl@3/bin/openssl`）或 `OPENSSL_BIN`，未找到时在 preflight 与验签阶段明确报错。
- **可信公钥与提交态 appcast**：`release_expected_sparkle_public_key` 严格只接受 `refs/remotes/$RELEASE_REMOTE/$RELEASE_MAIN_BRANCH:Easydict/App/Info.plist` 或显式 `RELEASE_SPARKLE_PUBLIC_KEY`，不再回退到本地可变 checkout；`validate_publish` 与 `release-github.sh publish` 在 PATCH 前均校验 `DRAFT_APPCAST_COMMIT:appcast.xml`。

## 进度

- [x] 创建活动执行计划 `2026-12-06-release-skill-phase1-hardening.md`。
- [x] 完成 Phase 1 脚本修复。
- [x] 完成文档收敛与链接核验。
- [x] 完成单测更新与回归测试。
- [x] 完成全量验证与 3 轮只读 Codex 交叉审查（最终 0 P0 / 0 P1 / 0 P2）。
- [x] 归档计划、记录 history 并创建本地 Git 提交。

## 验证

- `for f in .agents/skills/release-easydict/scripts/*.sh; do /bin/bash -n "$f" && bash -n "$f" || exit 1; done`：通过（exit 0）。
- `python3 -c 'import pathlib; [compile(p.read_text(encoding="utf-8"), str(p), "exec") for p in sorted(pathlib.Path(".agents/skills/release-easydict").rglob("*.py"))]; print("PY_COMPILE_OK")'`：通过（`PY_COMPILE_OK`）。
- `jq -es 'length == 1' .agents/skills/release-easydict/scripts/asc-workflow.json >/dev/null && asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：通过（`{"valid":true}`）。
- `git diff --check`：通过（exit 0）。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：`Ran 95 tests in 47.212s — OK`。
- Codex 只读独立审查（`sessionId: codex_9765fe89632b0ac8`，第 1–3 轮）：第 1 轮提出 3 P1 / 6 P2 / 3 P3，第 2 轮提出 1 P1 / 3 P2 / 1 P3；全部修复并增补回归测试后，第 3 轮复核确认 **No remaining P0, P1, or P2 findings**，并独立复验 95/95 测试通过。
- 实际构建/Notarize/真实 GitHub 发布未运行（仅通过本地 mock / bare repo / `test_*.py` 覆盖）。

## 完成条件

- Phase 1 清单全部勾选完成，所有校验命令与单元测试 100% 通过。
- 经过 `review` 与只读 Codex 交叉审查无遗留 P0/P1/P2 问题。
- 本计划归档至 `docs/exec-plans/completed/2026-12/2026-12-06-release-skill-phase1-hardening.md` 并创建本地提交。
