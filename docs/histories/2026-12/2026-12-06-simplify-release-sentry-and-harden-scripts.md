## 2026-12-06 | 任务：简化 Sentry 符号上传回 Xcode 并修复发布脚本审查发现

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-06-simplify-release-sentry-and-harden-scripts.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

核对并交叉审查发布技能变更后，按路线 2 将 Sentry 符号上传简化回 Xcode Build Phase，落地已对齐的审查修复，并将“面对多方案时必须明确推荐最佳实践”持久化为全局规则。

### 变更

- 按批准写入全局规则 `~/.gemini/GEMINI.md`（多方案决策时明确给出最佳推荐及关键取舍）。
- 路线 2 架构简化：删除 `.agents/skills/release-easydict/scripts/upload-dsym.sh`，从 `asc-workflow.json`、`release-build.sh` 与文档移除 `sentry_steps` / `symbols` 阶段；将自包含上传逻辑恢复到 `Easydict.xcodeproj/project.pbxproj` 的 `Upload Debug Symbols to Sentry` Build Phase，保留 `sentry.io,.sentry.io` 直连（支持环境变量覆盖、大小写 `NO_PROXY`/`no_proxy` 独立合并与 `*` 保护）、无凭据跳过（退出 `0` 不误报失败）、`dwarfdump --uuid` 校验与 `EASYDICT_SKIP_SENTRY_UPLOAD=YES` 开关，并移除对 `.agents/skills/` 的 `inputPaths` 耦合。
- 修复 `R-04`：将 `release-common.sh` 与 `release-package.sh` 中的 `release_no_proxy` 改为 `release_merge_no_proxy` + `release_run_with_direct_hosts`，分别保留 `NO_PROXY` 与 `no_proxy`、保持 `*` 语义及空覆盖原样继承。
- 修复 `R-05`：加固 `release-auth.sh` 中 `validate_private_file`，使用 `os.lstat` 检查非常规文件/软链、对解析后路径检查目录与权限及 macOS 扩展 ACL（`acl_get_file`），并在 `configure_sparkle_signing` 导出解析后的规范路径。
- 修复 `G-01` & `G-02`：从 `release-build.sh` 默认归档参数移除 `COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES` 避免 30MB+ 日志膨胀；抽取 `validate_release_cas_setting` 前移至 `release-preflight.sh` 第一步校验。
- 修复 `G-03`：在 `.agents/scripts/prewarm-source-packages.py` 入口 `mkdir` 前校验参数数量，拒绝软链 `locked_peer_root` 并按解析后父目录及 `seed.resolve() == destination` 做边界过滤。
- 文档与测试（`R-07`）：更新 `release-workflow.md` 与 `docs/releases/easydict.md`，在 `test_release_performance.py` 新增 6 项回归测试。

### 设计意图

将 Sentry 符号上传恢复为自包含的 Xcode Build Phase，从根源消除发布自动清理误删待补传 dSYM（R-01）、独立补传复活已清理目录与锁竞态（R-02）以及主工程反向耦合 Skill 目录的问题，同时在发布脚本中用统一的非破坏性代理合并、ACL 校验和前置参数验证守住边界。

### 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：通过。
- Xcode `Upload Debug Symbols to Sentry` Build Phase 冒烟测试：通过（`sh -n`、Debug 跳过、`EASYDICT_SKIP_SENTRY_UPLOAD=YES` 跳过、无凭据退出 `0` 跳过、大小写 `NO_PROXY`/`no_proxy` 合并与 `*` 保留）。
- `bash -n .agents/skills/release-easydict/scripts/*.sh`、`prewarm-source-packages.py` 与发布 Python 脚本 `compile()`、`jq -es 'length == 1'`、`asc workflow validate`：全部通过。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：87 项全部通过。
- 文档相对链接/锚点校验与 `git diff --check`：通过。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：构建成功（55s，`112 hits / 112 cacheable tasks (100%)`）。

### 受影响文件

- `~/.gemini/GEMINI.md`（仓库外全局规则）
- `Easydict.xcodeproj/project.pbxproj`
- `.agents/scripts/prewarm-source-packages.py`
- `.agents/skills/release-easydict/references/release-workflow.md`
- `.agents/skills/release-easydict/scripts/asc-workflow.json`
- `.agents/skills/release-easydict/scripts/release-auth.sh`
- `.agents/skills/release-easydict/scripts/release-build.sh`
- `.agents/skills/release-easydict/scripts/release-common.sh`
- `.agents/skills/release-easydict/scripts/release-package.sh`
- `.agents/skills/release-easydict/scripts/release-preflight.sh`
- `.agents/skills/release-easydict/scripts/upload-dsym.sh`（已删除）
- `.agents/skills/release-easydict/tests/test_release_performance.py`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-simplify-release-sentry-and-harden-scripts.md`

### 后续事项

- 跨 `fingerprint` 的 Release CAS 命中率仍待下个版本或隔离实验时实测。
