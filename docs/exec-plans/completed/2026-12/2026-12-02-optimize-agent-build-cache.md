# 优化 Agent 编译缓存管理与过期 DerivedData 自动清理

- 状态：completed
- 创建日期：2026-12-02
- 负责人：Antigravity
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Gemini 4 Neon (High)`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

`~/Library/Developer/Xcode/DerivedData/Easydict-Agent/` 下积累了多个历史 worktree 产物以及无上限的 `CompilationCache.noindex`（已达 7.3 GB）。同时，本机 `Easydict-debug.local.xcconfig` 仅覆盖了 CAS 路径而未开启 SDK/工具链前缀映射，导致 IDE 构建无法复用通用 PCM 反而撑大共享缓存；构建入口也缺少 checkout 级互斥锁和过期目录回收机制。

## 目标与范围

- 目标结果：
  1. 将默认 Agent CAS 迁至 `~/Library/Caches/Easydict/CompilationCache.noindex`，并默认设置 `COMPILATION_CACHE_LIMIT_SIZE=4G`（可由环境变量覆盖并校验格式）。
  2. 为 `agent-xcodebuild` 增加贯穿 `prewarm` 与 `xcodebuild` 的 checkout 文件锁。
  3. 增加过期 worktree（孤儿或闲置超过 3 天）Agent DerivedData 的安全自动清理与显式 `prune` 子命令，清理时跳过持锁目录并至少保留一份可用 `SourcePackages` 种子。
  4. 更新 `.agents/scripts/README.md` 文档及本机 `.local.xcconfig`。
- 允许修改路径：
  - `.agents/scripts/agent-xcodebuild.sh`
  - `.agents/scripts/agent-xcodebuild.py`
  - `.agents/scripts/prewarm-source-packages.py`
  - `.agents/scripts/README.md`
  - `docs/exec-plans/completed/2026-12/2026-12-02-optimize-agent-build-cache.md`
  - `docs/histories/2026-12/2026-12-02-optimize-agent-build-cache.md`
- 同任务 history：`docs/histories/2026-12/2026-12-02-optimize-agent-build-cache.md`
- 用户限制：不触碰当前正在运行调试会话的 IDE DerivedData 及仍被 `lldb-rpc-server` 占用的旧 CAS；闲置超过 3 天即自动清理；不执行 `git push`。
- 非目标：不改动应用业务代码或 Xcode 工程构建配置。
- 验收标准：静态检查、沙盒单元测试以及真实 `.agents/scripts/agent-xcodebuild.sh prune` 与 `build CODE_SIGNING_ALLOWED=NO` 均通过。

## 工作计划

1. 为 `.agents/scripts/prewarm-source-packages.py` 增加 `checkout_lock`、`checkout_dir_name`、锁感知预热与 `prune_derived_data`。
2. 新增 `.agents/scripts/agent-xcodebuild.py` 并让 `.agents/scripts/agent-xcodebuild.sh` 转发到该脚本，补齐默认 CAS 路径、4G 上限校验、checkout 锁、自动清理与 `prune` 入口。
3. 更新 `.agents/scripts/README.md`。
4. 运行静态检查、沙盒单测与真实 Debug 构建验证，随后执行代码审查并归档计划与 history。

## 风险与决策

- Xcode 27.2 `SWBCore.CASOptions.parseSizeLimit` 仅接受纯整数或单个大写后缀 `K`/`M`/`G`/`T`，脚本在传入前按 `^(0|[1-9][0-9]*[KMGT]?)$` 校验。
- 清理操作先加 `LOCK_EX | LOCK_NB` 再重命名到同目录 `.pruning-*` 临时目录后删除，避免与并发构建或种子读取冲突。
- 审查期间补充了 Python 3.9.6 兼容导入 `from __future__ import annotations` 与 `_active_worktree_names` 的目录存在性检查，均已复验。

## 进度

- [x] 更新 `.agents/scripts/prewarm-source-packages.py`
- [x] 新增 `.agents/scripts/agent-xcodebuild.py` 并更新 `.agents/scripts/agent-xcodebuild.sh`
- [x] 更新 `.agents/scripts/README.md`
- [x] 完成验证与审查并归档

## 验证

- `bash -n .agents/scripts/agent-xcodebuild.sh`、`/usr/bin/python3 -B -m py_compile .agents/scripts/agent-xcodebuild.py .agents/scripts/prewarm-source-packages.py`、`git diff --check` 全部通过。
- 沙盒单元测试（CAS 上限校验、`ENABLE_PREVIEWS=YES` 拒绝、`checkout_lock` 互斥/共享锁冲突、`prune_derived_data` 孤儿/超 3 天/锁跳过/种子保底）全部通过。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO` 真实构建通过（`561s`, `exit 0`, `765 hits / 3301 cacheable tasks (23%)`, CAS 位于 `~/Library/Caches/Easydict/CompilationCache.noindex` 当前 `1.8G`）；`.agents/scripts/agent-xcodebuild.sh prune` 复跑通过。

## 完成条件

- 所有静态检查、沙盒单测与真实 `prune`/`build` 验收通过，审查无未解决 finding，plan 已归档且 history 与本地提交已完成。
