## 2026-12-01 | 任务：迁移 Agent Xcode 脚本至 `.agents/scripts/` 并补全验证指南

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-01-refine-xcode-guide-and-agent-scripts.md)

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

复核提交 `e00bef84b` 的删减与重构后，将 `scripts/xcode/` 迁入 `.agents/scripts/`，改为在构建脚本内强制拦截 `ENABLE_PREVIEWS`，并补齐验证指南中被省略或偏移的约束。

### 变更

- 将 `scripts/xcode/{agent-xcodebuild.sh,prewarm-source-packages.py,README.md}` 迁移至 `.agents/scripts/`，清理原 `scripts/xcode/` 目录；目录深度不变，保留原有工作树 DerivedData 哈希。
- 在 `.agents/scripts/agent-xcodebuild.sh` 增加对环境变量和命令行参数中 `ENABLE_PREVIEWS` 的校验与拒绝（退出码 `2`），并在 `.agents/scripts/README.md` 更新脚本路径、补充仅清理对应 checkout 的提示，同时移除重复的文档级 `ENABLE_PREVIEWS` 与 Test Plan 切换说明。
- 更新 `docs/agents/build-and-test.md`：
  - 细化「选择验证」表格（区分构建图外脚本、无覆盖测试时构建配置、服务行为测试范围）并补回 Release/Archive/签名另行验证提醒。
  - 补回服务测试禁止写入真实密钥、伪造 endpoint/凭据和模拟响应的红线，并承接 Xcode `LocalEnvironment` / `Default` Test Plan 切换说明。
  - 明确 UI 验收前需核对 `com.izual.Easydict-debug` 并无需询问直接停止旧 Debug 实例或调试会话（含测试宿主区分、异常暂停排查、截图自检/脱敏/对照一致性与证据归属要求），避免多开 Debug 进程引发快捷键与状态冲突。
  - 补回未授权测试可运行分析、获授权避免过度抽象的要求，并将测试资源目录约定修正为 `EasydictTests/Resources/` 对应目录。

### 设计意图

将 Agent 专用构建辅助脚本从产品脚本目录抽离至 `.agents/scripts/`；用脚本硬拦截替代纯文档约束 `ENABLE_PREVIEWS`；在不破坏精简结构的前提下，恢复单实例 Debug 替换与真实服务测试等关键安全边界。

### 验证

- `bash -n .agents/scripts/agent-xcodebuild.sh`、`/usr/bin/python3 -m py_compile .agents/scripts/prewarm-source-packages.py`、`git diff --check`：均通过。
- 从 `/tmp` 运行 `.agents/scripts/agent-xcodebuild.sh --help` 返回 `0`；通过命令行参数和环境变量传入 `ENABLE_PREVIEWS=YES` 均返回 `2` 并输出拒绝提示。
- 从 `/tmp` 运行 `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：`exit 0`（144s / 总计 172s），成功预热 `SourcePackages`，CAS 命中 3234 / 3263；`prewarm-source-packages.py` 与迁移前一致。
- 全库扫描 `scripts/xcode` 仅余 `2026-12-01-xcode-validation-guide` 历史记录；14 处指向 `docs/agents/build-and-test.md` 的入站链接及锚点、`README.md` 与计划/历史互链检查均通过；`.agents/skills/` 与 `skills-lock.json` 未受影响。
- 未运行：`xcodebuild test`、`LocalEnvironment` 在线服务测试及实机 UI 启动验收（本任务仅调整构建脚本与规范文档）。

### 受影响文件

- `.agents/scripts/{README.md,agent-xcodebuild.sh,prewarm-source-packages.py}`（自 `scripts/xcode/` 迁入）
- `docs/agents/build-and-test.md`
- 本记录及关联执行计划

### 后续事项

- None
