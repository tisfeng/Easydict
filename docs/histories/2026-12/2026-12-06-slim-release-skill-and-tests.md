## 2026-12-06 | 任务：按路线 A 瘦身发布技能脚本与测试体系并修复公证/归档行为缺陷

**Links:** [Archived Exec Plan](../../exec-plans/completed/2026-12/2026-12-06-slim-release-skill-and-tests.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按照与 Codex 达成一致的路线 A 执行全面瘦身与清理，压缩 Phase 2/Phase 3 膨胀脚本与冗余测试、移除仅测试使用的生产子命令、修复已定位的公证与归档收尾行为缺陷，并在充分回归与 Codex 交叉复核通过后完成归档和本地提交。

### 变更

- 修复 Phase 3 两项行为缺陷并瘦身脚本：
  - `release_notarize.py`：移除 `_is_provably_preupload_transient_error()`、`_is_permanent_submit_error()` 及自动重提循环，每次未确认提交最多调用 1 次 `asc notarization submit`，失败后统一先核对 `asc notarization list`，无法唯一确认时保留 `status="submitting"` fail-closed；无论是 `inspect`、直接 `run`（无论是否携带 `--expect-resume`）还是历史未确认 `failed` 状态，均阻断重复提交或无确认重造，保留 `NO_PROXY`/`no_proxy`、超时上限、`Invalid`/`Rejected` 日志拉取与 DMG `final_artifact_sha256` 校验。
  - `release-build.sh`：抽取 `finalize_archive_success()` 消除主路径与 `clean-fallback` 重复逻辑；Archive 前保留 `release_validate_cache_layout` fail-closed，Archive 与 Sparkle 工具暂存成功之后的 `.last-used` 刷新、DerivedData LRU 剪枝及 `cas-metrics.json` 持久化改为非阻塞告警（`warning:`）。
  - `release-package.sh` 与 `release_build_cache.py`：抽取共享 `notarize_artifact_flow()`、`prepare_raw_app_zip()`/`prepare_raw_dmg()` 及指纹/CAS/参数定义 helper，精简重复代码，保留全部签名、`CDHash`、staging `.dmg` staple、`schema=2` 指纹和 `Podfile.lock`/`Pods/Manifest.lock` 一致性检查。
- 精简 Phase 2 生产脚本并清理死命令：
  - `release_lock.py` 与 `release_manifest.py`：删除仅测试调用的生产子命令 `coordinator-run`、`save-manifest` 及无调用函数 `acquire_coordinator_lock()`；在 `release_manifest.py` 新增共享 `verify_generation_ownership()`，消除 `release-cleanup.py` 与 `release-completion.py` 之间的重复实现。
  - `release-cleanup.py`、`release-completion.py`、`release-notes-sync.py` 与 `release_issues.py`：抽取通用目录检验、GitHub API 请求封装、临时 worktree 清理、Issue/PR 标记评论记录 `_record_target_comment()` 与终审校验 `_verify_recorded_marker_comment()`，清理未使用导入，保持全部并发锁、`active-publication` ID 不可变、远端 SHA appcast/Release 双检、Issue `close_before_event_id` 游标与追溯门禁。
- 按业务领域重组并瘦身 `tests/`：
  - 以聚焦的 `tests/test_release_notarize.py` 及并入 `tests/test_release_performance.py` 的 Build Cache/CAS/非阻塞告警用例替换 1,583 行的 `test_release_phase3_optimizations.py`。
  - 将 `tests/test_release_phase2_resilience.py` 从 3,164 行（30 项，含 18 个按轮次堆砌的巨型用例）收敛为 1,422 行左右（18 项聚焦领域与回归用例，全部走真实 `prepare-launch`/`bind-launch`/`recover-launch`/`run-isolated` 与 `acquire_python_version_writer`）。
- 同步文档与修正历史误写：
  - 更新 `docs/releases/easydict.md` 与 `.agents/skills/release-easydict/references/release-workflow.md` 关于单次提交 fail-closed 公证与非阻塞 Archive 收尾告警的契约描述；修正 `docs/histories/2026-12/2026-12-06-release-skill-phase2-hardening.md` 第 20 行（`RELEASE_NOTES.md`/`CHANGELOG.md` 改为 `changelog/<version>.md`、GitHub Release 正文与远端 commit SHA `appcast.xml`）。

### 设计意图

遵循 `docs/agents/coding-guidelines.md` 与 `docs/agents/build-and-test.md`，消除以“多轮防御/补丁”方式累积的样板复杂度、测试专用生产入口与低信号重复夹具，同时完整保留 Phase 1–3 所有实际生效的发布安全闸门，提升脚本与测试的可读性与维护速度。

### 验证

- `/bin/bash -n` 与 `bash -n`（`.agents/skills/release-easydict/scripts/*.sh`）、Python `compile()`（`scripts/*.py` 与 `tests/*.py`）、`jq`、`asc workflow validate`（`{"valid":true}`）、`git diff --check`、相对文档链接与本机绝对路径扫描：全部通过。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`（最终修改后执行）：**`Ran 119 tests in 154.289s — OK`**（相比基线 `136 tests in 248.065s` 耗时缩短 `93.776s`）。
- 行数实测：`.agents/skills/release-easydict/` 跟踪总量由 `27,447` 行降至 `23,160` 行（`-4,287` 行），其中 `tests/` 由 `10,157` 行降至 `7,362` 行（`-2,795` 行）。
- 独立只读 Codex 复核（`codex_f1cd3b83ba7a9f65`）：在修复初审发现的 2 项 P2 与 2 项 P3 后重测通过，终验确认 **`0 P0 / 0 P1 / 0 P2`**（另记录 1 项非阻塞 P3 报错顺序提示，两路径均 fail-closed）。

### 受影响文件

- `.agents/skills/release-easydict/references/release-workflow.md`
- `.agents/skills/release-easydict/scripts/release-build.sh`
- `.agents/skills/release-easydict/scripts/release-cleanup.py`
- `.agents/skills/release-easydict/scripts/release-completion.py`
- `.agents/skills/release-easydict/scripts/release-notes-sync.py`
- `.agents/skills/release-easydict/scripts/release-package.sh`
- `.agents/skills/release-easydict/scripts/release_build_cache.py`
- `.agents/skills/release-easydict/scripts/release_issues.py`
- `.agents/skills/release-easydict/scripts/release_lock.py`
- `.agents/skills/release-easydict/scripts/release_manifest.py`
- `.agents/skills/release-easydict/scripts/release_notarize.py`
- `.agents/skills/release-easydict/tests/test_release_notarize.py`（新增）
- `.agents/skills/release-easydict/tests/test_release_performance.py`
- `.agents/skills/release-easydict/tests/test_release_phase2_resilience.py`
- `.agents/skills/release-easydict/tests/test_release_phase3_optimizations.py`（删除）
- `docs/releases/easydict.md`
- `docs/histories/2026-12/2026-12-06-release-skill-phase2-hardening.md`
- `docs/histories/2026-12/2026-12-06-slim-release-skill-and-tests.md`（新增）
- `docs/exec-plans/completed/2026-12/2026-12-06-slim-release-skill-and-tests.md`（新增并归档）

### 后续事项

- None
