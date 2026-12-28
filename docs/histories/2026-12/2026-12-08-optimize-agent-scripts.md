## 2026-12-08 | 任务：全面梳理并精简提速 `.agents/scripts`

**Links:** None

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

全面梳理 `.agents/scripts` 中的过度防御规则，在保持外部调用契约、并发锁与安全边界完整的前提下删减一半以上代码并实现核心热路径百倍级提速。

### 变更

- **依赖预热、并发锁与清理（[`prewarm-source-packages.py`](../../../.agents/scripts/prewarm-source-packages.py)）**：555 行精简至 247 行（`-55.5%`）。
  - 用纯 Python 解析 `.git/HEAD`（支持 loose ref 与 `packed-refs`）替代逐包启动 `git rev-parse` / `git status` 子进程（66 依赖校验从 `2787.5ms` 降至 `14.33ms`，**195x** 提速）。
  - 用纯 Python 读取 `.git` / `commondir` / `worktrees/*/gitdir` 替代 `git rev-parse --git-common-dir` 与 `git worktree list` 子进程；仅在内容变化时更新 `.checkout-meta.json`。
  - 将克隆预热的双重 `relocate` 合并为单次 `seed -> destination` 路径重定位，移除冗余路径字符审查、二次引用扫描、两阶段 `.pruning-*` 重命名及锁内重复分类。
  - 为构建期 `prune_derived_data` 增加基于 `.last-prune` 的 1 小时节流（`prune` 子命令不受节流限制），并保持未加锁目录不计入保底可用种子。
- **构建入口（[`agent-xcodebuild.py`](../../../.agents/scripts/agent-xcodebuild.py)）**：363 行精简至 190 行（`-47.7%`）。
  - 日志流改为按 bytes 预过滤（仅包含 `warning:` 或 `cacheable task` 时解码匹配），非 TTY 输出取消逐行 `flush`，精简冗余整型溢出/边界校验，保留 `Project warnings: 0` 门禁与全部参数/环境变量契约。
- **静态预检（[`agent-preflight.py`](../../../.agents/scripts/agent-preflight.py)）**：585 行精简至 310 行（`-47.0%`）。
  - 复用 `git status --porcelain=v1 -z -uall` 消除多余的 `git ls-files --others` 及无变更时的 `git diff --check`，改用 `ThreadPoolExecutor` 并行执行 8 项检查，同进程探测 `Markdown==3.8.1`，并将 SwiftLint 改为变更项目 `.swift` 且未改 `.swiftlint.yml` 时定向检查（其余情况全仓检查）。
- **Debug 实例管理（[`agent-debug-app.py`](../../../.agents/scripts/agent-debug-app.py)）**：576 行精简至 290 行（`-49.7%`）。
  - 复用单次 `ps` 输出判断 Xcode 运行状态，消除 3 次重复 `pgrep -x Xcode` 与 `cleanup` 中的跨 worktree `git status` 检查；改用自适应短步长轮询（`0.02s -> 0.2s`），修复基于边界匹配的调试器 PID 归属判断，严格保留 `com.izual.Easydict-debug` 校验与测试宿主隔离。
- **文档同步**：更新 [`.agents/scripts/README.md`](../../../.agents/scripts/README.md) 中 SwiftLint 增量检查与自动清理节流说明。

### 设计意图

保留 `flock` 并发锁、`pass_fds`、`renamex_np(RENAME_EXCL)` 原子发布、至少保留一份有效 `SourcePackages` 种子、`com.izual.Easydict-debug` 唯一实例校验及发布缓存脚本 CLI 契约（3–4 参数校验与错误码 `2`），仅移除对本机受控 DerivedData/路径的冗余防护与高开销子进程轮询。

### 验证

- `py_compile`、`bash -n`、`git diff --check`：全部通过。
- 跨仓沙盒回归测试（5 项，含 `checkout_dir_name` 一致性、pure-Python worktree 对比 `git` CLI、`flock` 互斥、APFS 克隆与单次重定位、`prune` 孤儿/过期/未加锁跳过/节流保底、调试器 PID 边界匹配）：5/5 通过。
- `.agents/scripts/agent-preflight.py`：全部通过（优化前 `1312.2ms` / `--skip-swiftlint` `340.2ms`；优化后 `338.6ms` / `116.9ms`）。
- `.agents/scripts/agent-debug-app.py status` & `--json`：通过（优化前 `493.8ms`；优化后 `120.6ms`）。
- `python3 -B .agents/skills/release-easydict/tests/test_release_build_cache.py`：4/4 通过。
- `.agents/scripts/agent-xcodebuild.sh prune` & `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：通过（`Prewarmed SourcePackages`，`Compilation cache: 3244 hits / 3274 cacheable tasks (99%)`，`Project warnings: 0`，`98s`，`exit 0`）。

### 受影响文件

- `.agents/scripts/prewarm-source-packages.py`
- `.agents/scripts/agent-xcodebuild.py`
- `.agents/scripts/agent-preflight.py`
- `.agents/scripts/agent-debug-app.py`
- `.agents/scripts/README.md`

### 后续事项

- None
