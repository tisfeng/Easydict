## 2026-11-30 | 任务：修复 Copilot CLI 翻译和模型目录

**Links:** [执行计划](../../exec-plans/completed/2026-11/2026-11-30-copilot-cli-launch-options.md) · [Copilot CLI 1.0.103 变更](https://github.com/github/copilot-cli/releases/tag/v1.0.103) · [CLI 参数文档](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-command-reference)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

修复新版 GitHub Copilot CLI 拒绝旧启动选项导致的翻译失败，并校正模型刷新的错误提示。

### 变更

- 翻译和目录子进程根据已安装 CLI 的帮助共享隔离参数。旧版关闭远程控制和导出，新版通过 `--sync-session=off` 关闭历史同步。
- 在每次请求的临时目录中收集帮助输出；探测进程超过 10 秒仍未退出时将其终止并返回超时错误。
- 模型目录接受实测兼容的协议 3 和 4；其他协议仍走原有失败路径。
- 七种语言的刷新建议仅用于模型或推理强度选择错误，通用 CLI 错误直接显示原始原因。
- 服务测试覆盖参数、错误提示和真实模型目录，复用既有真实翻译用例。

### 设计意图

在同一临时目录和环境中探测 CLI 的选项。按二进制真实路径、修改日期和大小缓存成功结果，避免每次翻译都额外启动 CLI。保持原有无工具翻译、临时状态目录和模型缓存约束。

### 验证

- 使用 1.0.88 与 1.0.117 分别翻译同一条中性例句，均收到 4 个流式片段。模型目录分别返回 16 和 17 个模型。
- 两版均拒绝无效模型，原始错误分别来自 stderr 和 JSONL 的 `session.error`。
- 在补充帮助探测超时前，4 项默认回归测试及两版 CLI 的真实目录测试通过。String Catalog 的 7 种语言均保留同一占位符。
- 初次成功的 CLI 冒烟未指定模型。随后使用与 Easydict 相同的模型参数，CLI 明确拒绝已保存的旧模型；选择目录中的可用模型时返回月度额度错误。最终应用级正向翻译测试受阻。保留用户的模型选择。
- 此前的 Debug 构建在查询窗口显示旧模型与恢复步骤。设置页手动刷新呈现加载状态、更新完成时间并写入 17 个模型。
- 提交前静态复核两处启动参数、协议握手、错误分流和帮助探测的超时与清理，`scripts/agent-xcodebuild.sh build` 编译通过。按用户要求本轮未运行测试或调用 Copilot。

### 受影响文件

- `Easydict/Swift/Service/GitHubCopilot/GitHubCopilotEnvironment.swift`、`GitHubCopilotRunner.swift`、`GitHubCopilotCatalogClient.swift`
- `Easydict/Swift/Service/GitHubCopilot/GitHubCopilotError.swift`、`GitHubCopilotEventParser.swift`
- `Easydict/App/Localizable.xcstrings`
- `EasydictTests/Service/GitHubCopilot/GitHubCopilotServiceTests.swift`

### 后续事项

- 额度恢复后由用户在查询窗口使用已选模型翻译一句话，确认流式译文和最终结果。
