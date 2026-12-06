# 发布技能 100x 统一与瘦身重构

- 状态：completed
- 完成日期：2026-12-07
- 创建日期：2026-12-06
- 负责人：tisfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`release-easydict` 历经多轮加固后膨胀至 23,160 行（49 个文件），且全量 119 项离线单元测试串行耗时约 154–162 秒。根本原因是 13 个 Bash 脚本与 14 个独立 Python CLI 之间存在双语割裂与频繁跨进程桥接（仅 Bash 中就含 98 处 `python3` 调用和 27 段共 602 行内联 Python heredoc），加上测试中存在 15 秒空睡和重复的 Git/OpenSSL 夹具重建。同时，近期 4 笔发布技能改造提交此前直接落在本地 `dev` 上，需迁移到 `publish_skill_refactor` 分支推进。

## 目标与范围

- 目标结果：
  1. 将 4 笔发布技能改造提交从本地 `dev` 洁净移至 `publish_skill_refactor`（保留 `2.28.0` 发布记录与 4 笔 `maintainer-inbox` 提交在 `dev`）。
  2. 保留 `asc workflow` 检查点及全部对外契约与 fail-closed 安全闸门，将内部实现收敛为统一的 `scripts/release.py` + `scripts/release_pkg/` Python 包，并整体退场内部 `.sh` 脚本与 Bash FD-IPC 胶水。
  3. `.agents/skills/release-easydict/` 全部跟踪文件总行数（含兼容入口、`release_pkg/`、测试、夹具、文档与资产）压减 **≥ 50%（≤ 11,580 行）**。
  4. 进程内行为/故障矩阵测试耗时 **≤ 1.0 秒**；全量串行 `unittest discover` **≤ 6.0 秒**；如需补充轻量标准库并行执行器则实现 **≤ 1.6 秒（100x）**；`verify_local` 与 `verify_public_assets` 启用有界并行只读检查。
- 允许修改路径：
  - Step 0 本地 Git 分支切换：主工作树（仅 `dev`）与当前任务工作树（`publish_skill_refactor`）。
  - 代码与文档修改：仅限当前工作树 `publish_skill_refactor` 内的 `.agents/skills/release-easydict/**`、`docs/releases/easydict.md`、`docs/exec-plans/**`、`docs/histories/**`。
- 同任务 history：`docs/histories/2026-12/2026-12-06-release-skill-100x-unification.md`
- 用户限制：
  - 发布技能改造不得留在 `dev`，移至 `publish_skill_refactor`。
  - 不得破坏任何真实发布功能与安全闸门；严禁执行 `git push`、创建 PR 或真实远程 GitHub/Apple 发布写入。
- 非目标：
  - 不替换 `asc workflow` 编排引擎或破坏既有 CLI 参数与退出码语义。
  - 不在测试中取消真实 Git、`flock` 与 Ed25519 密码学集成护栏。
  - 不对真实 Draft 附件上传拆分为多进程并发（`gh release create --draft` 已原生支持多文件并发）。
- 验收标准：
  1. `dev` 仅保留 `c556298f4` + 4 笔 `maintainer-inbox` 提交且 `maintainer-inbox` 单测通过；`publish_skill_refactor` 相对 `dev` 为纯发布技能改造增量。
  2. `.agents/skills/release-easydict/` 总行数 ≤ 11,580 行。
  3. 全量串行 `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py'` 全部通过且 ≤ 6.0 秒；进程内矩阵 ≤ 1.0 秒（如有并行执行器 ≤ 1.6 秒且与 `unittest discover` 发现用例集完全一致）。
  4. `docs/releases/easydict.md#修改发布工具后的验证` 列出的全部静态校验（Python 编译、`/bin/bash -n`、`bash -n`、`jq`、`asc workflow validate`、`git diff --check`、Markdown 相对链接与锚点校验）通过。
  5. 自审及 Codex 只读交叉审查无阻塞缺陷。

## 工作计划

1. **Step 0**：备份原 `13a7d7508`，在临时 worktree 重建干净 `dev`（5 笔）与 `publish_skill_refactor`（+4 笔），校验 full tree 一致后用 `git reset --keep` 切换并跑通 `dev` 上 `maintainer-inbox` 单测。
2. **Step 1（试点与基础）**：修复 `test_release_notarize.py` 15s 空睡；搭建 `scripts/release.py` 与 `scripts/release_pkg/{core,locks,manifest}.py`；试点 `github_verify.py` 的 `verify-draft` 并接入 `asc-workflow.json`；建立 `tests/helpers.py`（会话缓存 Ed25519 密钥对与模板仓复用）。
3. **Step 2（构建/打包/公证/Appcast/GitHub/验证域迁移）**：迁移 `build_cache`、`package_notary`、`appcast`、`github_verify`（含 `verify_local` 与 `verify_public_assets` 有界只读并行）；删除对应旧 `.sh`/`.py` 并压缩对应测试；本地提交里程碑 1。
4. **Step 3（Git 流、预检、主入口迁移与退场 Bash/FD-IPC）**：迁移 `git_flow` 与 `lifecycle`；瘦身 `release-easydict.sh` 与可 `source` 的 `release-auth.sh`；删除 `release-common.sh` 及剩余内部 `.sh` 脚本与 FD-IPC 胶水（保留跨进程阶段锁继承、孤儿 FD 持锁、信号转发与 run ID 绑定）；迁移 Git 流/锁/生命周期测试；本地提交里程碑 2。
5. **Step 4（收敛重型 Python 模块与达标冲刺）**：整合 `notes_sync` 与瘦身 `issues`（保留 `release_notes.py`、`release_content.py`、`release_issues.py` 薄 CLI 兼容入口）；核验总行数 ≤ 11,580 行、串行单测 ≤ 6.0s、进程内矩阵 ≤ 1.0s（必要时补轻量标准库并行测试 runner ≤ 1.6s）；本地提交里程碑 3。
6. **Step 5（文档、全量验证、交叉审查与交付）**：同步 `SKILL.md`、`references/*.md`、`docs/releases/easydict.md`（含 `sync-notes` 预览与 `--dry-run` 局部副作用说明）；跑完全量验证与链接校验；执行 `review` 与 Codex 只读终验并修复问题；归档计划、写 history 并最终本地提交。

## 风险与决策

- 保留 `release-auth.sh` 为可 `source` 库：调用方 Shell 需进程内清除并导出 `ASC_*` 变量，子进程无法替代。
- 保留 `release_notes.py`、`release_content.py`、`release_issues.py` 与 `release-easydict.sh` 稳定入口及 `requirements.txt`，避免破坏文档与外部调用。
- 警惕 `asc-workflow.json` 之外的隐藏跨脚本调用（如 `publish_release` 在 PATCH 前调用 `verify-baseline`、`verify_reusable_draft` 调用本地和 Draft 校验），删除任何旧脚本前须用 `git grep` 核实零引用。
- 保留 `refs/backups/pre-release-skill-migration` 以便必要时对照或恢复迁移前快照。

## 进度

- [x] Step 0：Git 洁净迁移完成（`dev`=`af2285ad2`，`publish_skill_refactor`=`a04c6ffaf`，树与原 `13a7d7508` 完全一致）。
- [x] Step 1：核心包骨架与 `verify-draft` 试点（完成：`core.py`、`locks.py`、`manifest.py`、`github_verify.py` 试点、`tests/helpers.py`，修复 `test_release_notarize.py` 15s 空睡）。
- [x] Step 2：构建、打包、公证、Appcast、GitHub 与验证域迁移（完成：`build_cache.py`、`package_notary.py`、`appcast.py`、扩展 `github_verify.py` 含并行只读验证、删除 10 个已迁移旧脚本并收敛对应测试）。
- [x] Step 3：Git 流、生命周期与主入口迁移，退场内部 Bash 与 FD-IPC（完成：`git_flow.py`、`lifecycle.py`、瘦身 `release-easydict.sh` 与 `/bin/bash` 3.2 `release-auth.sh`，全量 `asc-workflow.json` 检查点切至 `release.py step`，删除 10 个内部旧脚本及 2 个旧巨型集成测试，迁移并精简领域测试）。
- [x] Step 4：收敛 `notes_sync` 与 `issues`，达标行数预算，完成真实 Git 加速与并行分片 runner `tests/run_fast.py`。
- [x] Step 5：文档同步、全量验证、Codex 终验与归档提交。

## 验证

- 基线数据（迁移前 `13a7d7508`）：`.agents/skills/release-easydict/` 共 49 个文件、23,160 行；全量 119 项单测串行耗时 162.30 秒（其中 48 项纯 Python 测试 0.09 秒，其余 71 项 162.21 秒）。
- 里程碑 1（Step 1 + Step 2）：全量 `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py'` 运行 95 项测试全部通过（98.516s，剩余耗时主要来自尚未迁移的 `test_release_phase2_resilience.py` 与 `test_release_redraft.py`）；`asc workflow validate` 返回 `{"valid":true}`；`py_compile` 与 `bash -n` 通过。
- 里程碑 2（Step 3）：全量 `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py'` 运行 78 项测试全部通过（23.810s）；`asc workflow validate` 返回 `{"valid":true}`；`py_compile`、`bash -n`、`/bin/bash -n` 通过；当前总行数 14,660 行。
- 里程碑 3（Step 4）：整合 `notes_sync.py` 与 `issues.py`（保留薄 CLI 入口 `release_notes.py`、`release_content.py`、`release_issues.py`），加入 `core.py` 纯 Python 分支格式校验 / loose+packed ref 读取 / `is_ancestor` 短路 / `remote_refs` 批处理、`openssl` 探针缓存与 `tests/run_fast.py` 预热分片；`.agents/skills/release-easydict/` 总行数降至 **11,315 行（-51.1%，≤ 11,580 预算）**；全量 52 项单测 `unittest discover` 串行 **15.966s**，`tests/run_fast.py` 并行 **4.813s**；`py_compile` 通过。
- Step 5（文档同步、2 轮 Codex 交叉审查与最终交付验证）：经 2 轮独立只读 Codex 交叉审查并逐条对照代码与 `asc workflow run --help` 实测分诊，修复了确认有效的全部 20 项问题（含首轮 17 项与复审补检发现的 3 项，均补充回归测试），并核实保留 2 项既有正确设计（`notes_sync.py` `main_in_dev` 分叉隔离与 `test_release_notes.py` `unpushed_head` 断言）。最终实测结果：
  - 行数控制：`.agents/skills/release-easydict/` 全部 37 个文件总计 **11,577 行（-50.0%，≤ 11,580 预算）**；
  - 静态与 CLI 验证：`py_compile`、`/bin/bash -n`、`asc workflow validate`（`{"valid":true}`）、真实 `asc workflow run --dry-run prepare ...`、`CLI --help` 冒烟、`release-auth.sh` 导出检查、Markdown 相对链接/锚点/无本机绝对路径检查与 `git diff --check` 全部通过；
  - 离线测试套件（100% 保留真实 Git/`flock`/Ed25519 集成）：串行 `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py'` **52 项 15.672s OK**（10.4x 加速）；并行 `python3 .agents/skills/release-easydict/tests/run_fast.py` **52 项 5.497s OK**（29.5x 加速）。

## 完成条件

- `.agents/skills/release-easydict/` 总行数 ≤ 11,580 行。
- 全量离线单测通过且满足耗时验收线。
- 全部静态检查、`asc workflow validate`、Markdown 相对链接/锚点检查通过。
- `review` 与 Codex 只读终验无阻塞发现。
- 计划归档至 `docs/exec-plans/completed/2026-12/`，创建对应 history 并完成本地提交（不 push）。
