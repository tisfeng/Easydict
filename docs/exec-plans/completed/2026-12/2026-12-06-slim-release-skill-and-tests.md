# 瘦身 release-easydict 发布脚本与测试体系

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

在 Phase 2 与 Phase 3 连续多轮加固后，`.agents/skills/release-easydict/` 膨胀至 27,447 行（基线 12,947 行），其中 `tests/` 达 10,157 行（136 个测试，全量耗时 248.065s）。按 `docs/agents/coding-guidelines.md` 与 `docs/agents/build-and-test.md` 审查，存在过度防御样板代码、死掉的仅测试用生产命令（`coordinator-run` / `save-manifest`）、按轮次堆砌的低信号巨型测试，以及 Phase 3 两个行为缺陷（`release_notarize.py` 猜测 pre-upload 重试、`release-build.sh` archive 成功后剪枝或遥测写盘阻断主流程）。

## 目标与范围

- 目标结果：按路线 A 瘦身 Phase 3 与 Phase 2 脚本及全部 `tests/`，修复两项 Phase 3 行为缺陷与一处历史记录文字错误，保留全部真实发布安全闸门，压缩代码体积与全量测试耗时。
- 允许修改路径：`.agents/skills/release-easydict/**`、`docs/releases/easydict.md`、`docs/exec-plans/**`、`docs/histories/**`
- 同任务 history：[2026-12-06-slim-release-skill-and-tests.md](../../../histories/2026-12/2026-12-06-slim-release-skill-and-tests.md)
- 用户限制：
  - 保留全部真实发布安全闸门，不降级安全性。
  - 删除仅测试使用的生产子命令与一次性低价值测试，不保留测试专用生产 hook。
  - 仅创建本地提交，不执行 `git push` 或远端写入。
  - 遵守 macOS `/bin/bash` 3.2.57 兼容及不提交本机绝对路径规则。
- 非目标：修改应用源码、`asc` CLI 自身实现，或跨出发布技能与文档目录的无关文件。
- 验收标准：
  - 静态检查（`/bin/bash -n`、`bash -n`、`python3 compile()`、`jq`、`asc workflow validate`、`git diff --check`）全部通过。
  - 全量 `unittest discover` 在干净工作区通过且耗时与行数显著下降。
  - Codex 只读复核（`codex_f1cd3b83ba7a9f65`）确认所有安全闸门完好、两项 P2 修复到位且 `0 P0 / 0 P1 / 0 P2`。
  - 形成归档计划、变更历史与单个本地 Angular 双语提交。

## 工作计划

1. 创建并维护本执行计划。
2. 瘦身 Phase 3 脚本（`release_notarize.py`、`release-package.sh`、`release_build_cache.py`、`release-build.sh`），并修复公证重试策略与非阻塞 archive 收尾警告两项缺陷。
3. 瘦身 Phase 2 生产脚本并移除仅测试用子命令 `coordinator-run` 与 `save-manifest` 及无调用锁 helper `acquire_coordinator_lock()`。
4. 按业务领域重组并瘦身 `tests/`（用 `test_release_notarize.py` + `test_release_performance.py` 替代 `test_release_phase3_optimizations.py`，并收敛 `test_release_phase2_resilience.py`）。
5. 同步更新 `docs/releases/easydict.md`、`.agents/skills/release-easydict/references/release-workflow.md`，并修正 `docs/histories/2026-12/2026-12-06-release-skill-phase2-hardening.md` 第 20 行文件名误写。
6. 执行全量静态检查、`unittest`、行数与耗时对比实测，并通过 Codex 交叉审查印证。
7. 归档执行计划、撰写变更历史、创建单个本地 Angular 双语提交（不 push）。

## 风险与决策

- 选择先瘦身 Phase 3 再按业务收敛 Phase 2 与全量 `tests/`（路线 A），保留 scoped CAS、`NO_PROXY`/`no_proxy`、DMG `final_artifact_sha256`、`LSMinimumSystemVersion` 等真实收益。
- `release_notarize.py` 删去 `_is_provably_preupload_transient_error()`、`_is_permanent_submit_error()` 及重试循环：每次未确认运行至多提交 1 次，任何失败先查 `asc notarization list`，未确认时保留 `status="submitting"` 并 fail-closed；匹配的 `submitting` 或旧 `failed` 状态在恢复或 rebuilt 前均严格 fail-closed，避免重复提交。
- `release_lock.py` 与 `release_manifest.py` 移除仅测试调用的 `coordinator-run`、`save-manifest` 与残留的 `acquire_coordinator_lock()`；测试改为使用真实的 `prepare-launch`/`bind-launch`/`recover-launch` 与 `acquire_python_version_writer`。

## 进度

- [x] 创建执行计划
- [x] Phase 3 脚本瘦身与缺陷修复
- [x] Phase 2 脚本瘦身与死命令清理
- [x] 全量 `tests/` 重组与瘦身
- [x] 文档与历史文字同步
- [x] 全量验证、指标实测与 Codex 复核
- [x] 归档与本地提交

## 验证

- 静态检查（最终代码编辑后重跑）：`/bin/bash -n` 与 `bash -n`（全部 `.sh`）、Python `compile()`（全部 `.py`）、`jq` 与 `asc workflow validate`（`{"valid":true}`）、`git diff --check`、markdown 相对链接与本机绝对路径扫描全部通过。
- 全量单元测试（最终代码编辑后重跑）：`python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v` -> **`Ran 119 tests in 154.289s — OK`**（基线为 `136 tests in 248.065s`，耗时减少 `93.776s`）。
- 体积变化实测：`.agents/skills/release-easydict/` 跟踪总行数由 `27,447` 降至 `23,160`（`-4,287` 行）；其中 `scripts/` 计 `15,195` 行，`tests/` 由 `10,157` 行降至 `7,362` 行（`-2,795` 行）；工作区已修改与删除文件统计 `16 files changed, 1562 insertions(+), 6177 deletions(-)`。
- 独立只读 Codex 复核（`codex_f1cd3b83ba7a9f65`）：初轮指出 2 P2 + 2 P3 并全部修复重测后，终验确认为 **`0 P0 / 0 P1 / 0 P2`**（另记录 1 项非阻塞 P3 报错文案顺序提示）。

## 完成条件

- 全量静态检查与单测通过且无跳过或放宽断言。
- Codex 独立审查结论为 `0 P0 / 0 P1 / 0 P2`。
- plan 已归档至 `docs/exec-plans/completed/2026-12/2026-12-06-slim-release-skill-and-tests.md`，history 与本地提交已完成。
