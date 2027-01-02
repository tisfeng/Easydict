## 2026-12-28 | 任务：设计并实现 Easydict 插件系统（Phase 0–4 全阶段）

- 状态：completed
- **Links:** None
- **Context:** `Antigravity / Gemini / macOS 27.2.1 / Xcode 27.3`

### 目标

确立 Easydict 插件系统架构规范并完整实现 Phase 0–4：沙盒 XPC JavaScript 运行时、Service/Action 双形态扩展、流式翻译、受控宿主能力、Bob 兼容层、设置与结果卡片 UI、开发者 CLI、AI Skill 与实机验收。

### 关键决策与变更

- **架构与 SDK**：定稿[插件系统架构设计](../../design-docs/plugin-system.md)（`apiVersion: 1`，Service + Action 双扩展），落地[开发者指南](../../plugins/README.md)、`easydict.d.ts`、`manifest.schema.json` 及 AI 开发 Skill（`.agents/skills/easydict-plugin/SKILL.md`），示例插件与 CLI/市场索引独立托管于 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins)。
- **Phase 0 & 1（沙盒运行时与 Service MVP）**：落地最小权限沙盒 `PluginRunner.xpc`、原生 `JavaScriptCore` + 核心 Web APIs、宿主代理 `PluginHTTPClient`（公网 HTTPS + 显式授权 `localhost`/内网、无条件封锁 `VaporServer` 端口、重定向复验、5 MB 上限、无共享 Cookie）、Keychain 凭据注入与 `PluginCryptoHelper` 签名辅助、watchdog `SIGKILL` + 冷重启恢复、`.edictplugin` / 文件夹原子复制到内部目录、`PluginInvocationSource` 来源校验，以及设置页无缝集成、`ServiceIcon` 与应用内插件市场。
- **Phase 2 & 3（Action、流式、宿主能力与 Bob 兼容）**：落地每插件隔离 KV 存储（`PluginStorage`，5 MB 配额）、Action 调度（纯宿主 `when` 匹配、查询结果卡片 `ellipsis.circle` 菜单、`ui.showToast`/`showText`/`query`、`clipboard.writeText`）、`easydict.http.stream` + `async function*` 流式翻译（UTF-8 多字节边界安全 + 流中取消）、受控宿主能力（`services.translate` 仅内置防递归、`detectLanguage`、`speak`、`vocabulary.add`）及 `BobCompatibilityAdapter`（`.bobplugin` 预解压 ZIP 安全校验 + `$option`/`$http`/`$log` 垫片）。

### 验证

- `.agents/scripts/xcode-build.sh verify` 覆盖 `PluginRuntimeTests`、`PluginManifestTests`、`PluginInstallerTests`、`PluginCoreIntegrationTests`、`PluginPhase23CoreTests`、`ServiceTabAdditionTests`：**43/43 通过**，0 跳过，`Project warnings: 0`。
- Signed Debug 构建 `codesign --verify --deep --strict` 通过，确认 `PluginRunner.xpc` 启用 Hardened Runtime 且仅含最小沙盒权限。
- `tsc --noEmit --strict` / `--allowJs --checkJs` 校验 SDK 与全部 6 个示例脚本 0 报错；`python3 -m unittest discover -s Tools/tests -v`（6/6 通过）；`.agents/scripts/agent-preflight.py --base dev` 全项 `[PASS]`。
- 通过 `agent-debug-app.py` 实机桌面 UI 验收：验证 `Example Dictionary` 英文测试词与干净音标（`/ ˈæp.əl /`）、`local-llm` 流式标签与本机环回二次确认、`vocabulary-action` 免改安装与查询卡片 Action 菜单执行及成功 Toast（`Saved "apple" (1 words)`），清理测试插件并完整恢复桌面状态。

### 后续

- 正式发版前在 Release Developer ID 归档与 Notarization 流程中复验内嵌 `PluginRunner.xpc` 公证链路。

### 2027-01-01 权限简化

在 `553b455cb` 中，保存私有数据和显示提示也要声明权限，且 `ui: true` 同时允许触发查询。
现在由宿主按本次调用区分查询和用户主动执行的操作。保留联网开关、内置服务确认和本插件密钥明文读取确认。
旧包的普通声明不再授予额外能力。旧版指定服务列表继续生效，重载不得把列表扩为全部服务。
定向测试覆盖 XPC 调用、存储、服务授权变更与日志脱敏。跨仓示例和分发包单独维护。

### 2027-01-01 查询与发音复审

[PR #1516](https://github.com/tisfeng/Easydict/pull/1516) 的复审发现，原先注入翻译函数的测试没有经过内置服务初始化，且 `localhost` 被字符串判断提前拦截。修复后通过 XPC 调用真实 Google、Apple 翻译，以回环别名验证首次请求和重定向，并在智能查询窗口验证单词自动查词。词典音频经宿主受控下载和本地解码后播放。DNS 校验发生在请求前，不代表在连接层固定 IP。功能变动同步至[长期说明帖](https://github.com/tisfeng/Easydict/issues/1523)。
