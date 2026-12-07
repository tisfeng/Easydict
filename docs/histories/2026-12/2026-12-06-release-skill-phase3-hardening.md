## 2026-12-06 | 任务：完成发布技能 Phase 3 Python 去重、编译缓存 LRU、公证轮询及 CAS 统计

**Links:** [Phase 3 Exec Plan](../../exec-plans/completed/2026-12/2026-12-06-release-skill-phase3-hardening.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

继续一次性推进并完成 `release-easydict` 三阶段加固计划的 **Phase 3** 全部剩余改进与验证（无需分步催促），包括 `M02` Python 公共模块去重、`M03` 编译缓存指纹收缩与 DerivedData LRU 清理、`M04` 公证提交/状态轮询收敛，以及 `CAS` Archive 指标观测落盘与完成记录汇总。

### 变更

- Python 公共模块去重（`M02`）：
  - 新增 [`release_common.py`](../../../.agents/skills/release-easydict/scripts/release_common.py) 提供统一 `now_iso8601`、`sha256_text`、`file_sha256`、`atomic_write_bytes`/`text`/`json`/`env`、`read_json_object`、`optional_json_object`、`read_env_file` 与内存 XML `serialize_appcast`。
  - 重构 `release_lock.py`、`release_manifest.py`、`release-cleanup.py`、`release-completion.py`、`release_notes.py`、`release_content.py`、`release_issues.py`、`release-notes-sync.py`、`release-appcast.py` 与 `release-public.py` 复用公共工具，严格保留各模块既有异常处理（含 `UnicodeDecodeError`、`CleanupError`、`ReleaseNotesError`、`ReleaseIssueError`）、`sha256_text(text=...)` 关键字兼容、`sync-notes` `os.link`/`fsync` 独占预览以及锁文件符号链接拒绝契约；更新 `test_release_performance.py` 独立拷贝夹具纳入 `release_common.py`。
- 紧凑编译缓存指纹、有界 LRU 清理与 `CAS` 观测（`M03`、`CAS`）：
  - 新增 `release_build_cache.py` 并在 `release-common.sh`、`release-build.sh`、`release-preflight.sh` 与 `release-completion.py` 落地：将指纹升级为 `schema=2`，不再对 `asc-workflow.json`/`release-common.sh`/`release-build.sh`/`export-options.plist`/`Podfile` 与版本号做缓存失效，改为哈希与 `archive_application` 共享的 `release_archive_effective_flags`、Xcode/SDK 与 SDK build 版本、归一化 `project.pbxproj`、`Package.resolved`、workspace/xcscheme、`Easydict.xcconfig`、全部 Pods Release 目标 xcconfig/脚本（含 `#include`）及锁文件一致性，并在构建入口拦截外部 `XCODE_XCCONFIG_FILE` / `TOOLCHAINS`。
  - 在写前先调用 `release_validate_cache_layout` 检查符号链接，按 `prewarm -> archive -> touch .last-used -> prune` 顺序管理 DerivedData LRU（默认保留含当前指纹共 3 份，可配置 `EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT`，跳过符号链接与非 64-hex 目录）。
  - 为每次归档生成 `archive_invocation_id` 写入 `build.env` 与独立日志文件，正确捕获并透传 `asc xcode archive` 退出码（不因日志准备或指标落盘误触发 `clean-fallback`），按末块语义解析 `CompilationCacheMetrics` 写入 `state/cas-metrics.json`，由 `release-completion.py` 在清理前强制校验 `(version, version_commit, attempt_id, archive_invocation_id)` 并汇总到完成记录 `build_metrics`。
- 公证提交/轮询收敛与恢复状态机（`M04`）：
  - 新增 `release_notarize.py` 并重构 `release-package.sh`：先执行 `reject_package_symlinks` 再启动计时与阶段操作；严格透传 `codesign --verify`/`-dv` 失败并绑定 `CDHash`；按 `(attempt_id, version_commit, kind, source_identity)` 命名带全量 `attempt_id` + 源摘要前缀 + 随机 nonce 的未 staple 制品（`.tmp/release/<version>/notary/`），拆分 `asc notarization submit --output json` 与 `status --output json` 轮询，按时间窗口在 `asc notarization list --limit 50` 恢复未知断连提交（S3 错误不因正文词汇误标 `failed` 或重传），`Invalid`/`Rejected` 失败保留终态并自动通过 `asc notarization log --fetch` 拉取或补抓诊断日志；DMG 保留未 staple 原件，经摘要校对后在 `.dmg` 暂存副本执行 staple/校验并原子替换 `artifacts/Easydict.dmg` 且记录 `final_artifact_sha256`；同步在 `release-cleanup.py`、`release-branch-sync.sh` 与 `release-redraft-git.sh` 纳入 `notary/` 归档与清理。
- 文档同步与回归测试：
  - 更新 `docs/releases/easydict.md` 与 `references/release-workflow.md`。
  - 新增 `tests/test_release_phase3_optimizations.py`，总测试用例扩充至 136 项。

### 设计意图

Phase 3 在保持现有全部发布入口、Phase 1/2 状态契约与 `toolchain_sha256` 安全拦截不变的前提下，消除 Python 基础代码重复、解除发布编排脚本改动导致的 Xcode 编译缓存冷失效，并解决长耗时 Apple 公证上传/轮询与 DMG stapling 中的断点恢复、重复提交和产物一致性风险。

### 验证

- `/bin/bash -n`（Bash 3.2）与 `bash -n` 检查 `.agents/skills/release-easydict/scripts/*.sh`：通过（`SHELL_SYNTAX_OK`）。
- Python 内存 `compile()` 遍历 `.agents/skills/release-easydict/**/*.py`：通过（`PY_COMPILE_OK`）。
- `jq -es 'length == 1'` 与 `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：通过（`{"valid":true}`）。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：`Ran 136 tests in 248.065s — OK`（0 失败、0 错误、0 跳过）。
- `git diff --check`、机器本地绝对路径扫描与文档相对链接校验：全部通过。
- 独立只读 Codex 交叉审查（`codex_66e20e61b11230aa`）：历经 5 轮审查并修复全部发现（含 `codesign` 错码透传、S3 `502` 正文防重传、`final_artifact_sha256`、符号链接写前检查与 CAS 末块/invocation ID 绑定等），第 5 轮终验确认 `0 P0 / 0 P1 / 0 P2 / 0 P3`。

### 受影响文件

- `.agents/skills/release-easydict/references/release-workflow.md`
- `.agents/skills/release-easydict/scripts/release-appcast.py`
- `.agents/skills/release-easydict/scripts/release-branch-sync.sh`
- `.agents/skills/release-easydict/scripts/release-build.sh`
- `.agents/skills/release-easydict/scripts/release-cleanup.py`
- `.agents/skills/release-easydict/scripts/release-common.sh`
- `.agents/skills/release-easydict/scripts/release-completion.py`
- `.agents/skills/release-easydict/scripts/release-notes-sync.py`
- `.agents/skills/release-easydict/scripts/release-package.sh`
- `.agents/skills/release-easydict/scripts/release-preflight.sh`
- `.agents/skills/release-easydict/scripts/release-public.py`
- `.agents/skills/release-easydict/scripts/release-redraft-git.sh`
- `.agents/skills/release-easydict/scripts/release_build_cache.py`
- `.agents/skills/release-easydict/scripts/release_common.py`
- `.agents/skills/release-easydict/scripts/release_content.py`
- `.agents/skills/release-easydict/scripts/release_issues.py`
- `.agents/skills/release-easydict/scripts/release_lock.py`
- `.agents/skills/release-easydict/scripts/release_manifest.py`
- `.agents/skills/release-easydict/scripts/release_notarize.py`
- `.agents/skills/release-easydict/scripts/release_notes.py`
- `.agents/skills/release-easydict/tests/test_release_performance.py`
- `.agents/skills/release-easydict/tests/test_release_phase3_optimizations.py`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-release-skill-phase3-hardening.md`
- `docs/histories/2026-12/2026-12-06-release-skill-phase3-hardening.md`

### 后续事项

- 三阶段发布技能全面加固路线（Phase 1 + Phase 2 + Phase 3）已全部完成；可在下次真实版本发布或演练时核验真实 Xcode Archive 与 Apple Notary 实测耗时与 CAS 跨指纹命中表现。
