# Phase 3 加固：`release-easydict` Python 公共去重、缓存指纹与 LRU、公证轮询及 CAS 统计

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

在 Phase 1（`aaee736f`）与 Phase 2（`08ebd0893`）先后完成即时安全闸门、内核 `flock` 互斥锁、全远端说明同步以及 Draft/Publish/Resume/Cleanup 状态机加固后，按照与只读 Codex 交叉协商锁定的三阶段路线推进 **Phase 3** 收官改造，聚焦四项收尾目标：`M02` Python 公共模块去重、`M03` 编译缓存指纹收缩与 DerivedData LRU 清理、`M04` 公证提交与状态轮询收敛，以及 `CAS` Archive 指标观测落盘与完成记录汇总。

## 目标与范围

- 目标结果：完成 Phase 3 全部脚本重构、缓存/公证状态机加固、文档契约同步与回归测试覆盖，并通过全量验证及独立只读 Codex 交叉审查。
- 允许修改路径：
  - `.agents/skills/release-easydict/**`
  - `docs/releases/easydict.md`
  - `docs/exec-plans/**`
  - `docs/histories/**`
- 同任务 history：[2026-12-06-release-skill-phase3-hardening.md](../../../histories/2026-12/2026-12-06-release-skill-phase3-hardening.md)
- 用户限制：不得执行 `git push`、创建 PR、修改远端 GitHub Release 或触发真实 Apple 公证/生产 Archive。
- 验收标准：
  - `M02`、`M03`（`schema=2` 指纹 + DerivedData LRU）、`M04`（submit/poll 拆分 + 恢复 + 日志抓取）、`CAS` 指标解析与完成记录汇总全部落实；
  - `/bin/bash -n` 与 `bash -n`、`python3` 编译、`asc workflow validate`、`unittest discover` 100% 通过；
  - 独立只读 Codex 交叉审查收敛至 `0 P0 / 0 P1 / 0 P2`，随后归档计划、记录 history 并创建本地提交。

## 工作计划

1. 创建活动执行计划。
2. 落实 `M02`：抽取 `.agents/skills/release-easydict/scripts/release_common.py`，统一原子写、时间戳、哈希、JSON/env 读写与 appcast XML 内存序列化，同时保留各脚本既有异常类型与边界契约，并更新独立拷贝测试夹具。
3. 落实 `M03` + `CAS`：新增 `.agents/skills/release-easydict/scripts/release_build_cache.py`，在 `release-common.sh` 与 `release-build.sh` 将构建指纹收缩为 `schema=2`（仅覆盖影响 Archive 编译的共享参数、Xcode/SDK 与 SDK build 版本、归一化 `project.pbxproj`、`Package.resolved`、workspace/xcscheme、`Easydict.xcconfig`、全部 Pods Release 目标配置/脚本与锁文件），实现写前路径检查、`prewarm` 先于 `.last-used` 有界 LRU 清理（默认保留 3 份），并以 `archive_invocation_id` 独立留档日志、精准捕获 `asc xcode archive` 退出码与 `CompilationCacheMetrics`，经 `release-completion.py` 严格绑定后汇总进完成记录。
4. 落实 `M04`：新增 `.agents/skills/release-easydict/scripts/release_notarize.py` 并更新 `release-package.sh`，按 `(attempt_id, version_commit, kind, source_identity)` 在重建上传包前检查已有公证状态，采用全长度 `attempt_id` + 源摘要前缀 + 随机 nonce 命名未 staple 制品，将 `submit --output json` 与 `status --output json` 轮询拆解，支持 S3 断连按列表窗口+时间戳唯一恢复（未知或 S3 5xx 错误保留 `submitting` 不重传）、`Invalid`/`Rejected` 失败保留并自动补抓诊断日志，以及 DMG 保留未 staple 原件 + `.dmg` 副本 staple + 原子替换 + 终态 SHA-256 校对；同步更新 `release-cleanup.py`、`release-branch-sync.sh` 与 `release-redraft-git.sh` 对 `notary/` 目录的处理。
5. 同步 `docs/releases/easydict.md` 与 `references/release-workflow.md`，编写 `tests/test_release_phase3_optimizations.py`。
6. 运行全量静态/Bash 3.2/单元测试并执行多轮只读 Codex 交叉审查直至 `0 P0/P1/P2`，归档计划、写 history 并创建本地提交。

## 风险与决策

- **在途运行与工具摘要升级边界**：`release_manifest.py` 会将新模块纳入 `tooling_sha256`，因此升级 Phase 3 前需先完成既有在途 run（升级检查 `.tmp/release/asc/runs/` 为空）。
- **M04 恢复优先于覆盖与防重传边界**：`notarize-app` 与 `create_notarized_dmg` 必须在重建或覆盖上传制品前先查询 `state/notarization-<kind>.json`，S3 上传阶段任何响应正文含错误关键词均不得绕过列表核对或误判为上传前/永久失败；DMG 保留未 staple 原文件并在 `.dmg` 暂存副本上执行 staple 与签名校验后原子替换最终产物并记录 `final_artifact_sha256`。
- **M03 共有参数与退出码真实性**：`archive_application` 与指纹计算复用 `release_archive_effective_flags`，独立校验 `xcodebuild`/`xcrun` 退出码并强制要求 Pods 在用时 `Podfile.lock` 与 `Pods/Manifest.lock` 一致。

## 进度

- [x] 创建活动执行计划 `2026-12-06-release-skill-phase3-hardening.md`。
- [x] 完成 `M02` Python 公共模块抽取与各脚本重构。
- [x] 完成 `M03` `schema=2` 编译缓存指纹、DerivedData LRU 与 `CAS` 指标落盘。
- [x] 完成 `M04` 公证提交/轮询解耦、恢复状态机与日志抓取。
- [x] 完成文档同步与 Phase 3 回归测试。
- [x] 完成全量验证与 5 轮只读 Codex 交叉审查（最终 `0 P0 / 0 P1 / 0 P2 / 0 P3`），归档计划、写 history 并创建本地提交。

## 验证

- `/bin/bash -n`（Bash 3.2）与 `bash -n` 遍历 `.agents/skills/release-easydict/scripts/*.sh`：全部通过（exit 0，`SHELL_SYNTAX_OK`）。
- `python3` `compile()` 遍历 `.agents/skills/release-easydict/**/*.py`：通过（`PY_COMPILE_OK`）。
- `jq -es 'length == 1'` 与 `asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json`：通过（`{"valid":true}`）。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：**`Ran 136 tests in 248.065s — OK`**（0 失败、0 错误、0 跳过）。
- `git diff --check`、机器本地绝对路径扫描与文档相对链接校验：全部通过。
- 独立只读 Codex 交叉审查（`codex_66e20e61b11230aa`）：历经 5 轮审查并修复全部发现后，第 5 轮终验确认 **`0 P0 / 0 P1 / 0 P2 / 0 P3`**。
- 真实线上 Apple 公证、生产 Archive 与真实 `xcrun stapler` 调用未执行（由单元测试中的本地替身与 CLI JSON 契约覆盖）。

## 完成条件

- Phase 3 全部清单勾选完成，所有静态检查、Bash 3.2 语法校验与单元测试（含 `test_release_phase3_optimizations.py`）100% 通过。
- 完成独立只读 Codex 交叉审查，遗留 P0/P1/P2 为 0。
- 本计划归档至 [2026-12-06-release-skill-phase3-hardening.md](2026-12-06-release-skill-phase3-hardening.md)，同步创建 history 并创建本地提交。
