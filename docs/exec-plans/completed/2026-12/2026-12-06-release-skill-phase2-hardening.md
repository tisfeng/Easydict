# Phase 2 加固：`release-easydict` 状态机、并发锁、同步重做与内容/Issue 边界加固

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

在 Phase 1（本地提交 `aaee736f`）完成即时安全闸门、Bash 3.2 修复与文档职责收敛后，按照与只读 Codex 交叉协商锁定的三阶段计划推进 **Phase 2**，重点解决进程级互斥锁与退出清理、已发布说明的全远程重算同步、Publish/Draft/Resume/Cleanup 状态机恢复、发布内容与 Issue 证据绑定，以及跨阶段失败注入回归验证。

## 目标与范围

- 目标结果：完成统一方案 Phase 2 全部脚本加固、文档契约同步与跨阶段失败注入回归测试，并通过全量单元测试与只读 Codex 交叉审查。
- 允许修改路径：
  - `.agents/skills/release-easydict/**`
  - `docs/releases/easydict.md`
  - `docs/exec-plans/**`
  - `docs/histories/**`
- 同任务 history：[2026-12-06-release-skill-phase2-hardening.md](../../../histories/2026-12/2026-12-06-release-skill-phase2-hardening.md)
- 用户限制：不得执行 `git push`、创建 PR 或修改远端已发布 Release。
- 非目标：Phase 3 专项（`M02` Python 公共模块去重、`M03` 编译缓存指纹缩窄/DerivedData LRU 清理、`M04` 公证状态轮询收敛、`CAS` 跨指纹复用率实测）不在本阶段范围内，仅在支持并发版本所需的范围内将 `resolve_generate_appcast()` 与共享构建 worktree `HEAD` 解耦。
- 验收标准：
  - `F03+F14`、`F05+F16`、`F10–F13`、`F15`、`F17–F20`、`M03`（仅 appcast 生成解耦）与 `M05` 跨阶段失败注入/并发测试全部落实并覆盖；
  - `/bin/bash -n` 与 `bash -n`、`python3` 编译、`asc workflow validate`、`unittest discover` 100% 通过；
  - 完成独立 Codex 交叉审查并达成一致后归档计划、写 history 并创建本地提交。

## 工作计划

1. 读取规范并创建活动执行计划。
2. 实现内核级进程持有锁与统一 `EXIT` 清理分发器（`F03` + `F14`：`scripts/release_lock.py`、`release-common.sh`、`release-redraft.sh`、`release-github.sh`、`release-easydict.sh` 等全部读写入口与跨版本发布全局锁 `publish-global.lock`）。
3. 重做 `release-notes-sync.py`（`F05` 完整版 + `F16`：commit SHA 不可变读取与 blob SHA 校验、纯远端 seed 构建 `main`/`dev` 更新、journal 驱动恢复与写前写后校对）。
4. 加固 Publish/Draft/Resume/Cleanup 状态机与解耦（`F10`–`F13`、`F15`、`M03` 解耦：`release-publish-git.sh`、`release-branch-sync.sh`、`release-completion.py`、`release-cleanup.py`、`release-easydict.sh`、`release-preflight.sh`、`release-build.sh`、`release-verify.sh`、`release-github.sh`）。
5. 加固发布内容与 Issue 跟进边界（`F17`–`F20`：`release_content.py`、`release_issues.py`、`release-completion.py`、`release-preflight.sh`）。
6. 对齐受影响文档契约（`references/release-workflow.md`、`references/issue-followup.md`、`docs/releases/easydict.md`），补齐 `M05` 失败注入与并发测试。
7. 运行全量校验与 `review` + 只读 Codex 交叉审查，修复全部有效 finding 后归档计划、写 history 并创建本地提交。

## 风险与决策

- **协调器与阶段脚本的双锁顺序与锁继承**：协调器先探活 `version.lock`，再获取 `stage.lock`，随后获取 `version.lock`，同时持双锁原子写入 `<version>.owner.json` 并将 `stage.lock` 释放给阶段脚本；同进程树子脚本通过继承 FD + `fstat` inode + 锁活跃校验复用 `stage.lock`，经由 `asc` 拉起的阶段脚本重新独占获取 `stage.lock` 并核验 token 与 `version.lock` 持锁状态，避免死进程后延迟子进程误写入或竞争者干扰协调器。
- **跨版本发布串行化**：`publish`、`release`、`sync-notes --execute`、`promote-previous` 通过 `publish-global.lock` 及持久化 `active-publication.json` 串行化，防止多版本交错更新 `main`/`dev`/`appcast.xml` 或同一前一 beta 晋升。
- **Draft 后局部本地提交边界与受限调和**：Publish 仅基于已冻结的 `DRAFT_APPCAST_COMMIT` 与远端 `dev` 构建集成，禁止隐式带入 Draft 之后尚未推送的本地 `dev` 提交；若 Release 已公开后远端 `main` 发生仅限允许文件差别的兼容前进，只在通过完整 appcast 校验与版本/构建守卫时前向调和。
- **attempt_id 与不可变 workflow**：每次启动在 `.tmp/release/asc/` 生成唯一 workflow 文件并持久化 manifest 与 `attempt.env`，`resume` 时绑定 `attempt_id`、workflow/工具字节摘要、ASC 版本和目标配置，防止旧 run 误改新轮产物。

## 进度

- [x] 读取规范并创建活动执行计划 `2026-12-06-release-skill-phase2-hardening.md`。
- [x] 完成 `F03+F14` 进程锁与统一 `EXIT` 清理分发器。
- [x] 完成 `F05+F16` 同步重做。
- [x] 完成 `F10–F13`、`F15` 与 `M03` 解耦加固。
- [x] 完成 `F17–F20` 发布内容与 Issue 边界加固。
- [x] 完成文档对齐、单测与 `M05` 跨阶段失败注入/并发测试。
- [x] 完成全量验证与只读 Codex 交叉审查，归档计划、写 history 并创建本地提交。

## 验证

- `/bin/bash -n`（Bash 3.2）与 `bash -n` 遍历 `.agents/skills/release-easydict/scripts/*.sh`：全部通过（exit 0）。
- `python3` `py_compile` 检查 `.agents/skills/release-easydict/**/*.py`：通过（`py_compile OK`）。
- `jq .` 与 `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：通过（`{"valid":true}`）。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：`Ran 125 tests in 203.085s — OK`（0 失败、0 错误、0 跳过）。
- `git diff --check`、机器本地绝对路径扫描与文档相对链接校验：全部通过。
- 独立只读 Codex 交叉审查（`codex_da4d4eb81377628c`）：10 轮收敛至 `0 P0 / 0 P1 / 0 P2 / 0 P3`。

## 完成条件

- Phase 2 全部清单勾选完成，所有静态检查、Bash 3.2 语法校验与单元测试（含 `M05` 回归套件）100% 通过。
- 完成 `review` 自审与只读 Codex 交叉审查，遗留 P0/P1/P2 为 0。
- 本计划归档至 [2026-12-06-release-skill-phase2-hardening.md](2026-12-06-release-skill-phase2-hardening.md)，同步创建 history 并创建本地提交。
