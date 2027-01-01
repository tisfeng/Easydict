# Easydict 插件开发指南（API v1）

本文是面向开发者与 AI 编程助手的单页自包含参考指南，涵盖 Easydict 插件系统的目录规范、Manifest 声明、Service / Action / 流式翻译契约、受控宿主能力、开发者 CLI 与可直接运行的示例。

- 类型定义：[`easydict.d.ts`](easydict.d.ts)
- Manifest 校验 Schema：[`manifest.schema.json`](manifest.schema.json)
- 完整架构规范：[`docs/design-docs/plugin-system.md`](../design-docs/plugin-system.md)
- 官方插件中心、示例插件与开发者 CLI：[tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins)
- 功能介绍与使用反馈：[插件系统说明帖](https://github.com/tisfeng/Easydict/issues/1523)

## 1. 快速开始

一个最小可运行的 Easydict 插件只需要两个文件：

```text
my-plugin/
├── manifest.json   # 插件元数据、权限、服务/动作与设置表单声明
└── main.js         # 入口脚本（实现 translate 或 actions[].handler）
```

可在 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins) 中使用零依赖 CLI 快速生成脚手架并校验打包：

```bash
python3 scripts/easydict-plugin.py init ./my-plugin --template service
python3 scripts/easydict-plugin.py validate ./my-plugin
python3 scripts/easydict-plugin.py pack ./my-plugin -o ./my-plugin.edictplugin
```

开发期可使用标准 JavaScript，或在本地用 TypeScript 搭配 [`easydict.d.ts`](easydict.d.ts) 编写后编译输出 `main.js`：

```js
/// <reference path="../../easydict.d.ts" />

async function translate(query) {
  return {
    text: query.text.trim().toUpperCase(),
  };
}
```

## 2. Manifest 参考（`manifest.json`）

完整字段约束见 [`manifest.schema.json`](manifest.schema.json)（Draft 2020-12）。核心字段如下：

| 字段 | 必填 | 说明 |
| --- | --- | --- |
| `manifestVersion` | 是 | 固定为 `1`。 |
| `apiVersion` | 是 | 固定为 `1`，对应本文 API v1 契约。 |
| `id` | 是 | 全局唯一 ID（反域名或 kebab-case，如 `com.example.my-translator`）。 |
| `name` | 是 | 显示名称（1–64 字符）。 |
| `version` | 是 | SemVer 版本号（如 `1.0.0`）。 |
| `main` | 是 | 相对路径入口脚本（如 `main.js`），禁止 `..` 与前导 `/`。 |
| `icon` | 否 | 相对路径 PNG 图标（≤ 512 KB 且 ≤ 512×512 px，省略时回退至 SF Symbol）。 |
| `permissions` | 否 | 只按需声明 `network`、`services` 和 `secrets.allowDirectRead`。三者默认关闭。 |
| `services` | 条件必填 | Service 声明数组（最多 1 个）。支持 `capabilities`（`translate`、`dictionary`）与 `streaming: true`。与 `actions` 至少声明其一。 |
| `actions` | 条件必填 | Action 插件贡献点数组，包含 `id`、`title`、`handler`、`contexts`（`query-result` 及 `result` 别名在 Phase 2 生效，`input-text` / `selection` 预留给后续界面入口）与 `when`（`hasResult`、`queryType`）。 |
| `options` | 否 | 声明式 SwiftUI 设置表单字段，支持 `text`、`secret`、`boolean`、`select`、`number`、`textarea`。 |

## 3. API v1 运行时契约

插件运行在独立沙盒进程 `PluginRunner.xpc` 的 macOS 原生 `JavaScriptCore`（ES2022+）中：

### 3.1 Service 插件与流式翻译

- **普通 Service 入口**：`async function translate(query: PluginQuery): Promise<PluginTranslationResult>`
  - `PluginQuery`：`{ text, from, to, context?, signal? }`
  - `PluginTranslationResult`：`{ text, detectedLanguage?, dictionary? }`
  - `PluginDictionaryResult`：`{ word?, phonetics?, definitions?, forms?, examples?, synonyms?, antonyms? }`（`phonetics[].text` 建议去掉首尾 `/`）
- **流式 Service 入口**：在 `manifest.json` 的 `services[0]` 中声明 `"streaming": true`，并实现异步生成器：

```js
async function* translate(query) {
  for await (const chunk of easydict.http.stream(url, {
    method: "POST",
    body: JSON.stringify({ prompt: query.text, stream: true }),
    signal: query.signal,
  })) {
    yield { delta: parseDelta(chunk) };
  }
}
```

### 3.2 Action 插件

Action 插件用于在查词结果上下文中执行后处理（如收藏生词、导出、二次整理）。`actions[].contexts` 中 `query-result`（含 `result` 别名）在 Phase 2 已生效，`input-text` 与 `selection` 预留给后续界面入口。宿主在触发前独立评估 `when: { hasResult, queryType }` 决定入口显隐，并在点击后调用 `actions[].handler` 指定的全局函数。基础的查询信息（`text`、`from`、`to`、`queryType`）与 `result` 快照会自动提供给结果区 Action。

```js
async function saveToVocabulary(context) {
  const word = context.text.trim();
  const list = (await easydict.storage.get("entries")) || [];
  list.unshift({ word, translation: context.result?.text || "" });
  await easydict.storage.set("entries", list);
  await easydict.ui.showToast(`Saved "${word}"`, "success");
}
```

### 3.3 宿主命名空间 `easydict`

- **基础能力（默认可用）**：
  - `easydict.env`：`appVersion`、`pluginId`、`pluginVersion`、`apiVersion`、`locale`、`platform`
  - `easydict.options`：`get`、`getString`、`getBoolean`、`getNumber`、`getSecret`（仅显式授权时可用）
  - `easydict.log`：`debug`、`info`、`warn`、`error`（写入 `logs/plugins/<plugin-id>/`）
  - `easydict.crypto`：`hmacSha256`、`sha256`、`md5`（支持 `{ secretRef: "<optionKey>" }`，在宿主侧完成签名）
  - `easydict.http.stream(url, init)`：宿主代理流式 HTTP 请求，返回 `AsyncIterable<string>`，遵守同样的 `permissions.network` 开关与 `VaporServer` 封锁策略
- **调用范围**。宿主按本次调用区分 Service 和 Action。同一个插件同时提供两者时，翻译函数仍然不能写剪贴板或触发新查询。
  - `easydict.storage`（Service 和 Action 均可使用）：`get`、`set`、`remove`、`keys`、`clear`，按插件 ID 隔离存储于 `PluginData/<plugin-id>/` 并受配额约束
  - `easydict.ui`（仅用户点击的 Action）：`showToast(message, style?)`、`showText(title, text)`、`query(text, options?)`
  - `easydict.clipboard`（仅用户点击的 Action）：`writeText(text)`（仅写，不开放读取剪贴板）
  - `easydict.services`（`permissions.services: true` 且用户授权，可能消耗付费额度）：`translate(text, { serviceId, from?, to? })`、`detectLanguage(text)`、`speak(text, language?)`（仅限调用内置服务，宿主强制防递归；调用 `translate` 时须显式指定 `serviceId`，内置服务 ID 按大小写不敏感匹配，如 `"google"`、`"apple"`、`"bing"`、`"deepl"`）
  - `easydict.vocabulary`（仅用户点击的 Action）：`add(entry)`

### 3.4 受控标准 Web API 与禁止项

- **可用 Web API**：`fetch`（宿主代理，支持 `auth` 凭据注入、`timeoutMs` 默认 15s、`signal`，响应上限 5 MB，不共享 App Cookie）、`console`、`URL`、`URLSearchParams`、`TextEncoder`、`TextDecoder`、`atob`、`btoa`、`setTimeout`、`clearTimeout`、`AbortController`。
- **明确不支持（禁止使用）**：
  - 无 DOM / 浏览器全局对象（`window`、`document`、`localStorage`、`XMLHttpRequest`、`WebSocket`）。
  - 无 Node.js 内置模块（`fs`、`path`、`os`、`child_process`、`http`、`crypto`、`Buffer`、`process`、`require`）。
  - 无直接文件系统读写、Shell 命令执行或直连 Socket。

## 4. 权限、凭据与安全边界

智能查询按服务的 `capabilities` 选择插件。查单词需声明 `dictionary`，翻译文本和句子需声明 `translate`，两者可以同时声明。使用自有密钥的服务应将必要的密钥选项标为 `required: true`，宿主会检查这些密钥是否全部配置。

词典的 `phonetics[].audioUrl` 需要联网权限和 HTTPS 地址。播放时宿主会重新检查插件状态和网络权限，校验重定向并限制下载大小。请提供直接可解码的音频文件，不要返回播放列表。

### 从旧版清单迁移

客户端仍可读取旧版普通权限字段。更新插件或使用新版 CLI 打包时，请按 [Manifest Schema](manifest.schema.json) 清理清单。

- 仅使用私有存储、宿主签名或 Action 交互时，可删除整个 `permissions`。联网或调用内置服务时，分别保留 `network: true` 或 `services: true`。旧版若只授权了指定服务，改用 `true` 会扩大范围，需用户重新确认。
- 使用宿主签名时删除 `permissions.secrets.signing`，保留 `options` 中的密钥配置和代码中的 `secretRef`。无需开启明文读取。
- 将显示提示、写剪贴板、发起查询和添加生词等操作移到 Action 的处理函数。即使用户手动展开 Service，宿主也会拒绝它发起的这些操作。

### 凭据与签名类 API

1. **默认推荐（Keychain 托管 + 宿主注入）**：在 `options` 中将敏感字段声明为 `type: "secret"`，调用 `fetch` / `easydict.http.stream` 时通过 `auth` 交由宿主注入（`bearer`、`header` 或 `query`），明文密钥全程不进入 JS。
2. **签名类 API（如百度、有道、火山引擎、企业内网）**：
   - 优先使用 `easydict.crypto`，传入 `{ secretRef: "apiSecret" }` 由宿主完成摘要/签名计算（见 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins/tree/main/plugins/app.easydict.example.signed-translator)）；
   - 若签名协议无法用标准原语表达，可在 `permissions.secrets` 显式声明 `allowDirectRead: true`。此时可省略 `directReadReason`，填写时须包含非空白字符且不超过 200 个字符。安装时会展示安全提示，用户确认后方可调用 `easydict.options.getSecret(key)`。
3. **内置凭据隔离**：Easydict 内置服务的任何凭据**绝不**向插件暴露。

### 网络权限与本地服务隔离

- **默认离线**：默认禁止所有网络请求；需要联网（包括调用公网 API、自定义中转站或本地 Ollama 等服务）时，在 `permissions` 中声明 `"network": true` 即可，安装弹窗会向用户展示网络访问提示。
- **硬性封锁 Easydict 本地端口**：无论是否开启 `permissions.network`，宿主网络代理（含重定向与 DNS 解析检查）始终无条件拦截指向 Easydict 自身 `VaporServer` 实际监听端口的本机请求，防止自我递归或绕过授权。

### 调用来源与启用授权

- 插件启用状态与左侧窗口服务列表开关统一联动，新安装插件默认停用，启用后遵循 Easydict 窗口服务查询规则。
- 宿主通过 `PluginInvocationSource` 统一校验调用来源，阻断外部 `LocalAPIService` / CLI 绕过授权直接触发插件。

## 5. 示例插件与开发者 CLI

全部官方示例插件（`uppercase`、`custom-translator`、`dictionary`、`signed-translator`、`local-llm`、`vocabulary-action`）以及零依赖脚手架/校验/打包工具 `scripts/easydict-plugin.py` 均统一维护在 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins)：

```bash
# 1. 创建插件脚手架（模板：service | dictionary | action | streaming）
python3 scripts/easydict-plugin.py init ./my-plugin --template service

# 2. 校验目录或 .edictplugin 压缩包
python3 scripts/easydict-plugin.py validate ./my-plugin
python3 scripts/easydict-plugin.py validate ./my-plugin.edictplugin

# 3. 校验并打包为干净的 .edictplugin
python3 scripts/easydict-plugin.py pack ./my-plugin -o ./my-plugin.edictplugin
```

开发态可在 Easydict「管理插件 → 开发者 → 链接本地开发目录（热重载）」中直接调试，普通安装则会自动复制到应用内部 `Plugins/` 目录。

## 8. 常见陷阱

- **把 `main.js` 写成 Node.js 或 ESM 模块**：沙盒内无 `require` 或文件系统模块解析；若用 TypeScript / 第三方纯 JS 工具库，请先打包为单个无外部依赖的 `main.js`，并在顶层声明入口函数。
- **网络被拒绝**。确认 `permissions.network` 为 `true` 并避开宿主 HTTP 服务端口。
- **操作被拒绝**。请将弹窗、写剪贴板、发起新查询和添加生词放进 Action 处理函数。调用内置服务需单独授权。
- **将 `secret` 字段放入普通 `text` 选项或写进 `default`**：`secret` 选项禁止设置 `default`，且会自动存入 macOS Keychain。
- **死循环或未传递 `query.signal`**：JS 同步死循环会触发宿主 watchdog 强杀 `PluginRunner.xpc` 并返回超时错误；发起 `fetch` 或 `easydict.http.stream` 时请始终传入 `signal: query.signal`。
- **响应体超过 5 MB**：请只请求必要的精简字段，避免拉取超大 HTML 或完整词库文件。

## 9. AI 辅助开发 Prompt 模板

可直接将以下模板与 [`easydict.d.ts`](easydict.d.ts)、[`manifest.schema.json`](manifest.schema.json) 一并提供给 AI 编程助手：

```text
请为 Easydict 插件系统（API v1）创建一个插件（Service / 流式 Service / Action）。

需求：
- 插件形态与功能：<描述目标 API、流式输出或 Action 后处理逻辑>
- 所需配置项与权限：<例如 API Key（secret）、loopback 本地地址、是否调用内置服务>

硬性约束：
1. 输出 `manifest.json`（严格符合 manifest.schema.json，manifestVersion: 1, apiVersion: 1）和单个自包含的 `main.js`。
2. 仅使用 easydict.d.ts 中声明的 API（translate / actions[].handler、fetch、easydict.env/options/log/crypto/http/storage/ui/clipboard/services/vocabulary 及核心 Web API）。
3. 严禁使用任何 DOM 或 Node.js API（无 window/document/fs/Buffer/require/process）。
4. 敏感凭据使用 type: "secret" 选项，优先通过 fetch 的 auth 字段或 easydict.crypto 的 { secretRef } 使用，不将密钥硬编码在代码中。
5. 联网声明 permissions.network: true，透传 signal。内置服务声明 permissions.services: true。存储和宿主签名不需要声明。仅在 Action 中调用 ui、clipboard、vocabulary。
6. 完成后使用 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins) 中的 `scripts/easydict-plugin.py validate <dir>` 和 `tsc --noEmit --allowJs --checkJs --lib es2022 --target es2022 <dir>/main.js` 校验通过。
```
