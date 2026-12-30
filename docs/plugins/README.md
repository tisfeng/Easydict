# Easydict 插件开发指南（API v1）

本文是面向开发者与 AI 编程助手的单页自包含参考指南，涵盖 Easydict 插件系统的目录规范、Manifest 声明、Service / Action / 流式翻译契约、受控宿主能力、开发者 CLI 与可直接运行的示例。

- 类型定义：[`easydict.d.ts`](easydict.d.ts)
- Manifest 校验 Schema：[`manifest.schema.json`](manifest.schema.json)
- 完整架构规范：[`docs/design-docs/plugin-system.md`](../design-docs/plugin-system.md)
- 官方插件中心、示例插件与开发者 CLI：[tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins)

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
| `permissions` | 否 | 权限声明（默认全拒绝），支持 `network`、`secrets`、`storage`、`clipboard`、`context`（预留给扩展上下文元信息）、`ui`、`services`、`vocabulary`。 |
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

Action 插件用于在查词结果上下文中执行后处理（如收藏生词、导出、二次整理）。`actions[].contexts` 中 `query-result`（含 `result` 别名）在 Phase 2 已生效，`input-text` 与 `selection` 预留给后续界面入口。宿主在触发前独立评估 `when: { hasResult, queryType }` 决定入口显隐，并在点击后调用 `actions[].handler` 指定的全局函数。基础的查询信息（`text`、`from`、`to`、`queryType`）与 `result` 快照会自动提供给结果区 Action，无需声明 `permissions.context`（`permissions.context` 预留给扩展上下文元信息，参见 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins/tree/main/plugins/app.easydict.example.vocabulary-action)）：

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
  - `easydict.http.stream(url, init)`：宿主代理流式 HTTP 请求，返回 `AsyncIterable<string>`，遵守同样的 `permissions.network` 白名单与 `VaporServer` 封锁策略
- **受控扩展能力（须在 `permissions` 中显式声明）**：
  - `easydict.storage`（`permissions.storage: true`）：`get`、`set`、`remove`、`keys`、`clear`，按插件 ID 隔离存储于 `PluginData/<plugin-id>/` 并受配额约束
  - `easydict.ui`（`permissions.ui: true`）：`showToast(message, style?)`、`showText(title, text)`、`query(text, options?)`
  - `easydict.clipboard`（`permissions.clipboard: true`）：`writeText(text)`（仅写，不开放读取剪贴板）
  - `easydict.services`（`permissions.services: true`）：`translate(text, { serviceId, from?, to? })`、`detectLanguage(text)`、`speak(text, language?)`（仅限调用内置服务，宿主强制防递归；调用 `translate` 时须显式指定 `serviceId`，内置服务 ID 按大小写不敏感匹配，如 `"google"`、`"apple"`、`"bing"`、`"deepl"`）
  - `easydict.vocabulary`（`permissions.vocabulary: true`）：`add(entry)`

### 3.4 受控标准 Web API 与禁止项

- **可用 Web API**：`fetch`（宿主代理，支持 `auth` 凭据注入、`timeoutMs` 默认 15s、`signal`，响应上限 5 MB，不共享 App Cookie）、`console`、`URL`、`URLSearchParams`、`TextEncoder`、`TextDecoder`、`atob`、`btoa`、`setTimeout`、`clearTimeout`、`AbortController`。
- **明确不支持（禁止使用）**：
  - 无 DOM / 浏览器全局对象（`window`、`document`、`localStorage`、`XMLHttpRequest`、`WebSocket`）。
  - 无 Node.js 内置模块（`fs`、`path`、`os`、`child_process`、`http`、`crypto`、`Buffer`、`process`、`require`）。
  - 无直接文件系统读写、Shell 命令执行或直连 Socket。

## 4. 权限、凭据与安全边界

### 凭据与签名类 API

1. **默认推荐（Keychain 托管 + 宿主注入）**：在 `options` 中将敏感字段声明为 `type: "secret"`，调用 `fetch` / `easydict.http.stream` 时通过 `auth` 交由宿主注入（`bearer`、`header` 或 `query`），明文密钥全程不进入 JS。
2. **签名类 API（如百度、有道、火山引擎、企业内网）**：
   - 优先使用 `easydict.crypto`（在 `permissions.secrets.signing` 声明 `hmac-sha256` / `sha256` / `md5`），传入 `{ secretRef: "apiSecret" }` 由宿主完成摘要/签名计算（见 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins/tree/main/plugins/app.easydict.example.signed-translator)）；
   - 若签名协议无法用标准原语表达，可在 `permissions.secrets` 显式声明 `allowDirectRead: true` 与 `directReadReason`，安装时将展示醒目安全提示，用户确认后方可调用 `easydict.options.getSecret(key)`。
3. **内置凭据隔离**：Easydict 内置服务的任何凭据**绝不**向插件暴露。

### 网络权限与本地/内网访问

- **默认拒绝**：必须在 `permissions.network` 逐条声明 `origin`、`methods`（及可选 `paths`）。HTTP 重定向目标也会重新校验白名单。
- **访问级别（`scope`）**：
  - `public-https`（默认）：仅允许公网 `https://` 接口。
  - `loopback` / `intranet`：支持本地 `localhost` / `127.0.0.1` 或局域网 `host:port`（明文 `http://` 必须显式指定端口），必须填写 `reason`，并在安装授权时展示醒目警告。
- **硬性封锁 Easydict 本地端口**：无论是否授权 `loopback` 或 `intranet`，宿主网络代理始终拦截指向 Easydict 自身 `VaporServer` 监听端口及本地接口的全部请求。
- **DNS 解析校验边界**：`PluginNetworkPolicy` 在 `URLSession` 执行 DNS 解析之前校验请求主机名（标准 `URLSession` 代理边界）；对于公网 HTTPS 源，连接建立阶段发生的 DNS rebinding 属于已知限制。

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
- **忘记声明 `permissions.network` 或遗漏重定向域名**：未声明的 `origin` / `method` / `path` 会直接被宿主拦截。
- **忘记声明扩展能力权限**：调用 `easydict.storage` / `ui` / `clipboard` / `services` / `vocabulary` 前，必须在 `permissions` 中开启对应布尔开关。
- **将 `secret` 字段放入普通 `text` 选项或写进 `default`**：`secret` 选项禁止设置 `default`，且会自动存入 macOS Keychain。
- **死循环或未传递 `query.signal`**：JS 同步死循环会触发宿主 watchdog 强杀 `PluginRunner.xpc` 并返回超时错误；发起 `fetch` 或 `easydict.http.stream` 时请始终传入 `signal: query.signal`。
- **响应体超过 5 MB**：请只请求必要的精简字段，避免拉取超大 HTML 或完整词库文件。

## 9. AI 辅助开发 Prompt 模板

可直接将以下模板与 [`easydict.d.ts`](easydict.d.ts)、[`manifest.schema.json`](manifest.schema.json) 一并提供给 AI 编程助手：

```text
请为 Easydict 插件系统（API v1）创建一个插件（Service / 流式 Service / Action）。

需求：
- 插件形态与功能：<描述目标 API、流式输出或 Action 后处理逻辑>
- 所需配置项与权限：<例如 API Key（secret）、loopback 本地地址、storage/ui 权限>

硬性约束：
1. 输出 `manifest.json`（严格符合 manifest.schema.json，manifestVersion: 1, apiVersion: 1）和单个自包含的 `main.js`。
2. 仅使用 easydict.d.ts 中声明的 API（translate / actions[].handler、fetch、easydict.env/options/log/crypto/http/storage/ui/clipboard/services/vocabulary 及核心 Web API）。
3. 严禁使用任何 DOM 或 Node.js API（无 window/document/fs/Buffer/require/process）。
4. 敏感凭据使用 type: "secret" 选项，优先通过 fetch 的 auth 字段或 easydict.crypto 的 { secretRef } 使用，不将密钥硬编码在代码中。
5. 所有网络请求必须在 manifest.json 的 permissions.network 中精确声明 origin、methods 和 paths（loopback/intranet 须填写 reason 且明文 http 须指定端口），并将 signal 透传给 fetch / easydict.http.stream。
6. 完成后使用 [tisfeng/easydict-plugins](https://github.com/tisfeng/easydict-plugins) 中的 `scripts/easydict-plugin.py validate <dir>` 和 `tsc --noEmit --allowJs --checkJs --lib es2022 --target es2022 <dir>/main.js` 校验通过。
```
