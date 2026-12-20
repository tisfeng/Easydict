# Easydict 使用指南

Easydict 是一款 macOS 词典和翻译应用，支持输入翻译、划词翻译、截图 OCR、朗读以及多种词典、翻译与 AI 服务。

## 安装

支持 macOS 13.0 及以上（macOS 11/12 可使用旧版 [2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2)）。

- **Homebrew（推荐）**：`brew install --cask easydict`
- **手动安装**：从 [GitHub Releases](https://github.com/tisfeng/Easydict/releases) 下载最新版本。

### 开发者构建

项目使用 Swift Package Manager 管理依赖。推荐使用 Xcode 27（需搭载 Apple 芯片且运行 macOS Tahoe 26.6 或更高版本的 Mac）。
Xcode 26.6 编译应用图标时会在 `actool` 失败。

从源码编译与本地签名配置请见[贡献指南 · 开始开发](../../../CONTRIBUTING.md#开始开发)。

## 快速上手

| 操作 | 默认快捷键 | 说明 |
| --- | --- | --- |
| 输入翻译 | `Option + A` | 打开输入窗口，按 Return 查询 |
| 鼠标划词 | 无 | 选中文本后悬停或点击查询图标 |
| 快捷键划词 | `Option + D` | 查询当前选中的文本 |
| 截图翻译 | `Option + S` | 框选区域识别文字并翻译 |
| 静默截图 OCR | `Option + Shift + S` | 识别区域文字并复制到剪贴板 |
| 显示迷你窗口 | `Option + F` | 打开迷你查询窗口 |

可在“设置 → 翻译 → 更多快捷键”和“设置 → 截图 → 更多快捷键”中修改全局快捷键，或为剪贴板翻译、翻译并替换、润色并替换等操作设置快捷键。

划词时默认不排除任何语言。要对某些语言隐藏查询图标，请在“设置 → 划词 → 图标触发条件 → 排除语言”中勾选一种或多种语言。选择“不排除任何语言”可清空列表。排除语言和最小字符长度只影响图标是否自动显示，不影响快捷键划词。

## 系统权限

在“系统设置 → 隐私与安全性”中按需授权（重装或更换签名后可能需要重新授权）：

- **辅助功能**：划词取词与文本替换。
- **屏幕录制**：截图翻译与截图 OCR。
- **自动化**：配合浏览器或快捷指令时使用。

## 截图 OCR 与朗读

- **OCR**：默认使用 Apple Vision OCR（同时支持提取二维码），可在“设置 → 截图”启用有道回退，或切换为支持图片的 OpenAI / Codex 模型（公式会保留为可编辑 LaTeX）。
- **朗读（TTS）**：支持 Apple、百度、Bing、Google 和有道，可在 TTS 设置中切换默认语音与自动朗读。

## 配置服务

打开“设置 → 服务”可添加、启停、排序服务，并为主窗口、悬浮窗口和迷你窗口分别勾选服务。完整服务清单与访问条件见[服务总览](./SERVICES.md)。

词典专题配置：[Apple Dictionary](./How-to-use-macOS-system-dictionary-in-Easydict.md) · [MDict](./How-to-use-MDict-in-Easydict.md) · [Apple 翻译](./How-to-use-macOS-system-translation-in-Easydict.md)

### 本地 CLI 服务

支持直接调用本机已登录的 AI CLI，无需单独申请 API Key。通用步骤：在终端安装并登录对应 CLI → 在“设置 → 服务”添加该服务 → 确认检测到 CLI 路径后点击“验证”。模型与推理等级均可在设置页刷新并选择。

#### Codex 翻译

安装并登录 `codex` CLI 后即可添加使用（原内置 ChatGPT 托管登录已由本地 `codex` CLI 替代）。

#### GitHub Copilot 翻译

安装支持 ACP 的 `copilot` CLI（如 `brew install --cask copilot-cli`）并在终端运行 `copilot login` 完成授权后添加使用。翻译在隔离环境中运行，不保留对话历史。

#### Antigravity 翻译

安装支持 ACP 的 `agy` CLI 并在终端运行 `agy` 或 `agy acp --login` 完成登录后添加使用。翻译在独立隔离环境中运行，不污染本机 Antigravity 对话历史。

## 隐私与结果

- 在“设置 → 通用”中可按需开启**收藏与历史记录**（默认关闭），用于记录查询历史并添加/查看收藏；最近 10 张诊断截图默认保留于应用日志目录。
- AI 结果支持 Markdown 渲染，词条可收藏，卡片支持复制、重试与折叠。

## 应用内快捷键

仅在 Easydict 窗口位于前台时生效：

| 快捷键 | 操作 |
| --- | --- |
| `Return` / `Shift + Return` | 查询 / 换行 |
| `Command + K` / `Command + Shift + K` | 清空输入 / 清空输入和结果 |
| `Command + Shift + C` / `Command + Shift + J` | 复制原文 / 复制第一条结果 |
| `Command + I` / `Command + S` / `Command + R` | 聚焦输入 / 朗读原文 / 重新查询 |
| `Command + T` / `Command + P` / `Command + Y` | 交换语言 / 固定窗口 / 隐藏窗口 |
| `Command + 小键盘 +/-` | 调整结果字号 |
| `Command + Return` / `Shift + Return` / `Shift + D` | 使用 Google / 欧路 / Apple 词典查询 |

## URL Scheme 与 PopClip

可从其他应用通过 URL 发起查询（`text` 需 URL 编码）：

```text
easydict://query?text=hello%20world
```

配合 [PopClip](https://www.popclip.app/) 使用时，可安装以下 AppleScript 扩展：

```applescript
-- #popclip
-- name: Easydict
-- icon: iconify:ri:translate
-- language: applescript
tell application "Easydict"
  launch
  open location "easydict://query?text={popclip text}"
end tell
```

## 本地 HTTP 翻译接口

开发客户端时，可查阅 [HTTP 接口文档](./HTTP_API.md) 或导入 [OpenAPI 规范](../openapi.yaml)。文档包含请求参数、流式响应、错误处理和可运行的示例。

1. 在「设置 → 通用 → 应用集成」开启 HTTP 服务器，保持 Easydict 运行。默认端口为 `8080`。改端口后关闭再开启服务器，以显示的监听地址为准。
2. 点「管理 HTTP 翻译服务」，或进入「设置 → 服务 → HTTP」。点「＋」添加要调用的服务（例如下方的 Google），再打开该行的开关。所有能访问该端口的应用都能使用已允许的服务，在线请求可能消耗账号额度。
3. 点服务名查看模型与凭据要求。复制地址和 JSON 请求体，或复制完整 cURL 在终端执行。复制本身不会发请求。从 `POST /translate` 响应的 `translatedText` 读取译文。

```bash
curl http://127.0.0.1:8080/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"Good morning.","targetLanguage":"zh-Hans","serviceType":"Google","recordVocabulary":false}'
```

- 必填字段为原文 `text`、目标语言 `targetLanguage` 和翻译服务 `serviceType`。省略 `sourceLanguage` 时自动识别原文语言。
- 语言代码优先匹配已支持的完整标签，如 `pt-BR`。也可以传入 `en-US`、`zh-TW` 等地区标签，分别解析为 `en`、`zh-Hant`。
- 可选的 `recordVocabulary: false` 仅跳过本次请求的生词本写入。省略或设为 `true` 时遵循用户设置。
- `POST /translate` 会等到翻译完成后一次性返回 JSON。要使用内置 AI，可在上例中将 `serviceType` 改为 `"BuiltInAI"`，并加上 `"queryType": 1`，让短语也按翻译处理。
- 两个翻译接口都接受可选的 `context` 字符串。使用默认 AI 翻译提示词时，可传入标题或相邻原文帮助消歧。例如，翻译 `"They have long trunks."` 时可传 `"context": "We are watching elephants."`。模型只需翻译 `text`，生词本不保存 `context`。上下文仅用于本次请求，使用在线 AI 时会一并发送给服务商。
- 省略 `context` 或传入空白字符串可保持原有行为。自定义提示词、查词、句子分析和不支持上下文的服务会忽略此字段。
- 如果服务支持流式输出，也可以向 `POST /streamTranslate` 发送相同字段，通过服务器发送事件（SSE）逐段读取译文。使用在线服务时，原文会发送给所选服务。

### 授权与排错

- HTTP 403 和 `reason: "http_service_disabled"` 表示服务器正在响应，但指定的翻译服务未获 HTTP 授权。两个接口都会返回 JSON，`/streamTranslate` 此时不会开启 SSE。用 `serviceType` 确认完整服务标识，按 `message` 提示在「设置 → 服务 → HTTP」中添加并开启该服务。
- HTTP 400 时检查完整标识和请求字段。Codex 使用 `CodexCLI`，需先登录 CLI。流式请求还需选择支持 SSE 的服务。
- 新安装和从旧版授权列表升级时，HTTP 服务列表默认为空。即使之前已开启服务器，也需要手动添加并启用服务。已手动添加的服务及开关状态会保留。授权记录无法读取时会拒绝翻译，请在 HTTP 列表重置并重新选择。
- 关闭单项会阻止新的翻译请求，已发送的内容无法撤回。重启服务器保留选择。`/ocr`、`/detect` 和 `/selectedText` 只受总开关控制。详见[服务授权与共享设置](./SERVICES.md#http-翻译授权)。

## 常见问题

- **选中英文时没有图标，但按 `Option + D` 能查词？** 升级时会保留你在旧版中手动排除的语言。如果在“设置 → 划词 → 图标触发条件 → 排除语言”中勾选了“英语”，请取消勾选。若只有短词不显示图标，可调低“最小字符长度”。
- **划词或截图无效**：检查辅助功能 / 屏幕录制权限，授权后重启 Easydict；若目标应用禁止复制，改用截图翻译。
- **单个服务报错**：检查该服务是否启用，以及 API Key、CLI 登录或网络状态。
- **语言不支持**：不同服务的语种覆盖不同，可切换其他服务。
- **设置未生效**：退出并重新打开 Easydict，确认未同时运行多个版本。

## 参与贡献

[贡献指南](../../../CONTRIBUTING.md) · [如何翻译 Easydict](./How-to-translate-Easydict.md) · [GitHub Issues](https://github.com/tisfeng/Easydict/issues)
