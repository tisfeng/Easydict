## 2026-12-11 | 任务：新增 Antigravity CLI 本地翻译服务并抽取共享 ACP 内核

- **Links:** Issue #1262 · PR #1451（基于 PR #1449 的 `02a444bff`）
- **Context:** `Antigravity / Gemini 4 Neon / macOS 27.2.1 / Xcode 27.2 (27B52) / agy 1.5.27`

### 目标

为本机已登录 Google Antigravity CLI（`agy`）的用户新增免 API Key 的本地翻译服务，复用共享 LLM CLI 基础设施并消除 ACP 客户端代码重复。

### 关键决策与变更

- **抽取共享 `CLIACPClient` 内核**：将 `GitHubCopilotACPClient` 与 `Antigravity` 重复的 ACP daemon 生命周期、启动合并、会话管理、取消与退出等待抽取为 `LLMCLI/CLIACPClient`（并给 `CLIJSONLProcess` 增加有界退出等待），两家 ACP 生产代码合计净减约 1,300 行。
- **采用 `--gemini-dir <sandbox>/gemini` 隔离而非事后清理历史**：实测保留真实 `HOME` 时 `agy acp` 会拉起用户全部全局 MCP 子进程（6 进程、峰值 344 MB RSS）并写入 `~/.gemini` 历史；传入临时 `--gemini-dir` 后既保留 macOS Keychain 登录态，又隔离用户全局 MCP/权限规则与对话历史（降至 1 进程、约 203 MB RSS、零历史污染），彻底删除了原先的 `conversations clean` 清理状态机及其并发竞态。
- **空闲 120s 自动退出**：保留常驻热复用（`session/new` 从 ~3s 降至 10ms，远快于单次 `agy -p` 约 14.8s），并将空闲驻留从 30 分钟缩短为 2 分钟以控制内存占用。
- **接入与文档精简**：注册 `AntigravityCLIService`（`.agentCLI` 分组、默认禁用、v1 纯文本）、补齐 7 语种文案与图标；精简重构中英文 `GUIDE.md` 与任务历史模板。

### 验证

| 项目 | 结果 |
| --- | --- |
| `agy acp` 隔离对照（实测） | 无 `--gemini-dir`：6 进程 / 344 MB 峰值 / 242 MB 空闲；加 `--gemini-dir`：1 进程 / 203 MB / `init` 0.071s / 零历史残留 |
| `xcodebuild build-for-testing` | 通过（0 个项目警告） |
| 单元测试 & 静态预检 | `Default`、`LocalEnvironment`（`AntigravityCLIServiceTests`）与 `agent-preflight.py` 全通过 |

### 后续

- 如后续开放 Antigravity 图片输入或 OCR，需先验证 `session/prompt` 图像负载隔离边界再扩展 `supportsOCR()`。
