# 插件系统架构设计

- 状态：adopted
- 初次记录：2026-12-28
- 最近更新：2027-01-01
- 功能说明与反馈：[Issue #1523](https://github.com/tisfeng/Easydict/issues/1523)。插件功能、安装入口、授权或兼容性发生变化时，更新该帖正文和开发指南。在 [PR #1516](https://github.com/tisfeng/Easydict/pull/1516) 开放期间同步更新 PR 正文，保留历史讨论与验证材料。合并时保留长期说明帖。

## 背景

Easydict 内置了多种翻译与词典服务，但随着小众翻译 API、企业内网/本地自建模型服务以及查词后处理工作流需求增长，将所有第三方接入持续合入主仓会带来较高的维护成本、依赖膨胀与发版延迟。

引入插件系统的目标是在不破坏主应用稳定性、启动性能与安全边界的前提下，为社区与高级用户提供受控、隔离且对 AI 辅助开发友好的扩展机制。

## 设计目标与定位

- **Service + Action 双重扩展能力**：
  - 一个包可提供一个普通或流式查询服务以及多个结果操作。宿主按每次调用的类型决定可用能力。
- **AI 友好的开发者体验**：
  - 提供完整的 TypeScript 类型声明（`easydict.d.ts`）、JSON Schema 校验文件（`manifest.schema.json`）、面向开发者与 AI 编程助手的单页精简规范文档及官方示例插件；后续阶段补齐脚手架 CLI 与 Agent Skill，降低编写合规插件的门槛。
- **零信任隔离与可恢复性**：
  - 插件代码运行在独立沙盒进程中，默认无直接网络与文件系统权限；任何脚本死循环、崩溃或越权请求均不能影响 Easydict 主进程。
- **与现有架构平滑融合**：
  - 本地目录布局遵循 [`app-path-management.md`](app-path-management.md)，设置与授权界面遵循 [`ui-design.md`](ui-design.md)，公开协议与内部查询模型解耦。

## 插件包格式与本地存储布局

### 分发包与开发态目录

- **分发格式**：采用 `.edictplugin` 扩展名的标准 ZIP 归档包，支持 macOS 双击或拖拽安装。
- **开发态加载**：支持直接加载未打包的普通文件夹（plain folder），方便本地调试与快速迭代。
- **包内核心结构**：包含 `manifest.json`（元数据、权限、配置项 Schema 与入口声明）、入口脚本（如 `main.js`）及可选静态图标资源（PNG）。

### `AppPathManager` 目录布局

插件相关本地文件统一纳入 [`AppPathManager`](app-path-management.md) 管理，按实际 bundle ID 隔离正式版（`com.izual.Easydict`）与 Debug 版（`com.izual.Easydict-debug`）：

```text
~/Library/Application Support/<bundle-id>/
├── Plugins/                 # 已安装插件的解压包体（按 <plugin-id>/ 隔离）
├── PluginData/              # 插件受管持久化数据（按 <plugin-id>/ 隔离，由宿主代理）
├── PluginRegistry/          # 插件注册表、启用与授权状态索引（独立于包体目录）
├── cache/
│   └── plugins/             # 可重新生成的插件缓存（继承 cache/ 不参与备份策略）
└── logs/
    └── plugins/             # 插件运行与调试日志（纳入统一日志导出边界）
```

路径查询保持无副作用，由写入方显式创建目录；将注册表、用户数据与插件包体分离，保证应用升级或插件更新时保留用户的启用状态、授权配置与服务排序。

### 原子事务式安装与更新

1. 在临时暂存目录解压 `.edictplugin` 包，严格校验 ZIP 条目，拒绝路径穿越（`..`）与符号链接逃逸。
2. 校验 `manifest.json`（符合 `manifest.schema.json`、`apiVersion` 兼容、插件 ID 合法性）、入口文件存在性及图标/包体体积上限。
3. 通过文件系统原子替换更新 `Plugins/<plugin-id>/`，再原子写入 `PluginRegistry/` 状态索引。
4. 任一步骤失败均自动回滚并清理暂存目录，确保已安装旧版本、用户配置与 Keychain 凭据不受破坏。

## 运行时与进程隔离

### JavaScript 执行引擎

- 运行时直接执行标准 JavaScript（开发期借助 `easydict.d.ts` 原生支持 TypeScript 编写与编译产物打包）。
- 引擎采用 macOS 原生 `JavaScriptCore`（JSC），无需捆绑 Node.js 或独立 V8 运行时，避免安装包体积与内存膨胀。
- 支持 `async/await` 异步函数模型（如 `translate(query)` 返回 Promise）。

### 沙盒 XPC 隔离（`PluginRunner.xpc`）

- 在 `Easydict.app` 内嵌入独立的 XPC Service：`PluginRunner.xpc`。
- `PluginRunner.xpc` 启用最小权限 App Sandbox（`com.apple.security.app-sandbox = true`），**不授予**直接网络访问（`network.client` / `network.server`）或用户文件系统读写权限。
- 主应用与 `PluginRunner.xpc` 之间通过共享的 `PluginProtocol` 传递请求、取消信号、宿主代理调用与结构化结果。

### Watchdog 超时、硬终止与恢复

- **不依赖私有 API**：禁止使用 `JSContextGroupSetExecutionTimeLimit` 等私有 JSC API，也不依赖无法抢占同步死循环的单一 `NSXPCConnection.invalidate()`。
- **Watchdog 硬终止**：宿主为每次插件调用启动 watchdog 计时器；一旦脚本触发超时或陷入同步死循环（如 `while (true) {}`），宿主向卡死的 `PluginRunner.xpc` 进程执行强制终止，立即向调用方返回超时错误。
- **干净恢复**：下一次正常查询自动拉起全新的 `PluginRunner.xpc` 进程并重建执行上下文，确保单次插件故障不会导致后续查询永久不可用。
- **取消与防串果**：连续输入触发新查询时，宿主沿用 `QueryService` 的 `resultGeneration` 与 `Task` 取消机制，向运行中的插件发送取消信号（触发 JS 侧 `AbortController` 并中止宿主代理 HTTP 请求），同时丢弃过期代次的结果。

## 标准 JS API、Host API 与版本化公开协议

### 受控标准 Web API 子集

`PluginRunner.xpc` 在 JSC 上下文中注入精简、贴近现代 Web 标准的运行时 API，降低学习与 AI 生成成本：

- **受控 `fetch` 子集**：所有请求经 XPC 桥接至宿主代理执行，受网络开关、请求取消、超时（默认 15s）与响应体大小上限（5 MB）约束。
- **核心 Web API**：`console`（`log` / `warn` / `error`，转发至插件日志）、`URL`、`URLSearchParams`、`atob` / `btoa`、`TextEncoder` / `TextDecoder`、`setTimeout` / `clearTimeout`、`AbortController`。

### `easydict` 宿主命名空间

在全局提供只读/受控的 `easydict` 命名空间：

- `easydict.env`：宿主版本、插件版本、协议版本（`apiVersion`）、应用语言环境等只读上下文。
- `easydict.options`：读取用户在设置表单中配置的非敏感选项值。
- `easydict.log`：结构化日志输出（按级别写入 `logs/plugins/<plugin-id>/`）。
- 宿主加密/签名辅助接口：供签名类 API 安全生成摘要或签名（详见下方安全章节）。

### 版本化公开协议与模型解耦

- 公开协议在 `manifest.json` 中显式声明 `apiVersion: 1`，定义稳定的输入输出契约：
  - `PluginQuery`：标准化查询输入（待查文本、源语言、目标语言、上下文元信息）。
  - `PluginTranslationResult`：翻译结果（译文 `text`、可选 `detectedLanguage` 及扩展字段）。
  - `PluginDictionaryResult`：词典释义、音标、词性及例句等结构化字段（可随 `translate(query)` 一并返回 `{ text, detectedLanguage?, dictionary? }`）。
- 宿主通过 `PluginResultMapper` 将公开协议单向映射为内部 `QueryModel` / `QueryResult`，避免内部数据结构演进直接破坏既有插件。

## 安全、凭据与网络权限模型

### 凭据管理与签名类 API 支持

- **默认机制（Keychain 托管 + 宿主注入）**：
  - 插件声明的敏感配置项（API Key、Secret 等）由宿主统一存入 macOS Keychain，不落盘明文。
  - 发起宿主代理 `fetch` 时，由宿主按声明自动注入凭据（支持 `bearer`、`header`、`query` 模板占位符），插件脚本默认无法直接读取明文密钥。
- **Phase 1 签名类 API 支持**：
  - 为兼容百度、有道、火山引擎及企业内网等依赖请求签名的 API，Phase 1 提供两类受控能力：
    1. **优先方式 — 宿主侧加密/签名辅助接口**：提供 `HMAC-SHA256`、`MD5`、`SHA256` 等宿主加密/签名原语，支持以 Keychain secret 引用作为输入参数完成签名计算，明文密钥全程不进入 JS 运行时。
    2. **兜底方式 — 显式 opt-in 敏感凭据读取声明**：当目标接口存在无法由标准原语表达的特殊签名流程时，允许插件在 Manifest 中显式声明敏感凭据访问权限，并在安装及授权界面向用户展示醒目的安全风险提示。
- **内置服务凭据绝对隔离**：Easydict 内置服务的任何凭据（Keychain 密钥、内置 Token、本地 CLI 鉴权信息等）**绝不**向任何插件暴露。

### 权限与执行边界

- `permissions.network` 允许通过宿主访问公网、本机和内网 HTTP(S)。宿主隔离 Cookie，复验重定向，限制请求时间和体积，并拦截本机 Easydict HTTP 服务端口。
- `permissions.services` 需要用户确认，允许调用内置翻译、语言检测和发音。保留单次调用次数限制，禁止插件互调。旧版指定服务列表仍按原范围执行，扩大范围需重新确认。
- `permissions.secrets.allowDirectRead` 需明确确认，仅限本插件密钥。使用凭据引用签名无需声明算法。
- 插件私有存储按插件 ID 隔离并限制容量。结果快照由宿主在用户点击操作时提供。两者无需声明。
- 宿主从待处理请求中读取执行类型，只有 Action 可写剪贴板、显示提示或文本、发起查询和添加生词。Service 手动展开时仍属于查询。旧版普通权限字段可读取，但不能放宽这些限制。

### 启用状态与调用来源校验

- 插件启用状态与窗口左侧服务列表开关统一联动（新安装插件默认停用，启用后直接遵循 Easydict 现有窗口服务查询与折叠规则，不重复引入独立的「查询模式」设置项）。
- **调用来源强校验（`PluginInvocationSource`）**：
  - 在查询入口显式传入 `PluginInvocationSource`（区分应用内查询与 `LocalAPIService` / CLI / 文本替换调用）。
  - 严格阻断外部 `LocalAPIService` 或 CLI 入口绕过授权直接调用插件。

## 与 Easydict 现有架构集成

### 服务接入与注册

- **`PluginQueryService`**：封装单个插件服务的查询执行、取消、错误映射与状态管理，通过 `PluginResultMapper` 产出标准 `QueryResult`。
- **动态 `QueryServiceFactory` 注册**：在 `QueryServiceFactory` 提供动态服务注册钩子，按已安装插件注册表加载 Service 插件，不影响既有内置服务的静态注册与行为。

### 缺失插件占位保护

- 当用户曾在窗口服务列表中编排过某插件，而该插件随后被卸载、禁用或加载失败时，`ServiceStore` 与 `ServiceTabViewModel` 使用缺失插件占位模型保留其原始位置与基础元数据，避免静默清空用户的窗口服务排序与配置，同时在界面中给出清晰的缺失状态提示与清理入口。

### 统一图标抽象（`ServiceIcon`）

- 引入统一的 `ServiceIcon` 枚举，覆盖三种来源：
  1. 内置 Asset Catalog 图标；
  2. 插件提供的 PNG 图标（安装与加载阶段强制校验文件体积与像素尺寸上限，防止异常资源拖慢列表渲染）；
  3. SF Symbol 兜底图标。
- 遵循 [`ui-design.md`](ui-design.md) 的视觉克制原则，避免装饰性色块或风格割裂。

### 声明式 SwiftUI 设置表单

- 插件仅在 `manifest.json` 中以声明式 Schema 描述配置项（文本输入、密码/Keychain 字段、布尔开关、单选枚举、说明文本等），不直接渲染自定义原生 UI。
- 宿主在设置页详情区由外层统一拥有 `Form`（严禁嵌套 `Section`），按 Schema 自动生成原生 macOS 分组表单控件，并统一复用设置页标准弹窗容器、留白规范及应用内 `locale` 透传机制（见 [`ui-design.md`](ui-design.md)）。

## 分发

插件中心校验包摘要并展示审核状态。外部安装显示来源警告。两种来源使用相同的宿主执行边界。

## 验收标准

Phase 1 对外公测前须满足以下端到端验收基线：

1. **3 个典型场景示例插件**：
   - 公网 HTTPS 标准翻译服务插件（Keychain 托管凭据 + `bearer`/`header` 宿主注入）；
   - 签名鉴权类翻译 API 插件（验证宿主侧 `HMAC-SHA256` / `MD5` / `SHA256` 签名辅助或显式声明流程）；
   - 本地/内网翻译服务插件（验证声明 `permissions.network: true` 后可连接本地或局域网服务，无需逐地址授权，且仍无法访问 Easydict 自身的本机服务端口）。
2. **1 个故障与安全测试插件**：
   - 覆盖 JS 同步死循环（`while (true) {}`）、长耗时超时、未声明联网时访问网络、尝试请求 Easydict 自身 `VaporServer` 监听端口、超大响应体（> 5 MB）与畸形返回值，验证隔离、拦截、错误提示及后续正常查询无缝恢复。
3. **应用升级持久化测试**：
   - 模拟替换升级 `Easydict.app` 与原地更新 `.edictplugin`，验证 `Plugins/`、`PluginData/`、`PluginRegistry/`、Keychain 凭据、窗口服务排序及敏感能力授权状态全部完整保留。

## 取舍

- **选择 `JavaScriptCore` + 独立 `PluginRunner.xpc` 而非内嵌 Node.js / Deno**：显著减小安装包体积与常驻内存，并天然依托 macOS App Sandbox 实现进程级隔离；代价是仅提供受控 Web API 子集而非完整 Node.js 生态。
- **由宿主代理全部网络与凭据注入而非放开沙盒网络权限**：增加了 XPC 序列化与代理层实现成本，但换取了统一的请求与重定向校验、`VaporServer` 环回防护以及默认的明文密钥隔离。
- 普通能力依赖执行类型，减少声明负担。旧版查询脚本中的交互操作需要移到 Action。

## 重新评估条件

- macOS `JavaScriptCore` 或 XPC 沙盒机制变化导致进程隔离、Watchdog 终止或内存占用表现不再满足要求。
- 社区插件普遍需要更复杂的自定义 UI、流式双向协议或本地二进制依赖，现有声明式表单与受控 Web API 子集成为主要瓶颈。
- 插件数量与生态规模扩大，需要引入强制代码签名验证、在线商店分发或多实例隔离机制。
