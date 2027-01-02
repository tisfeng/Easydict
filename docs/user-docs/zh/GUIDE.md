# Easydict 使用指南

Easydict 是一款 macOS 词典和翻译应用，支持输入翻译、划词翻译、截图 OCR、朗读以及多种词典、翻译与 AI 服务。

## 安装

支持 macOS 14 及以上版本。macOS 13 用户请下载 [2.31.0](https://github.com/tisfeng/Easydict/releases/tag/2.31.0)，macOS 11 和 12 用户请下载 [2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2)。

- **Homebrew（推荐）**：`brew install --cask easydict`
- **手动安装**：从 [GitHub Releases](https://github.com/tisfeng/Easydict/releases) 下载最新版本。

## 快速上手

| 操作 | 默认快捷键 | 说明 |
| --- | --- | --- |
| 输入翻译 | `Option + A` | 打开输入窗口，按 Return 查询 |
| 鼠标划词 | 无 | 选中文本后悬停或点击查询图标 |
| 快捷键划词 | `Option + D` | 查询当前选中的文本 |
| 截图翻译 | `Option + S` | 框选区域识别文字并翻译 |
| 静默截图 OCR | `Option + Shift + S` | 识别区域文字并复制到剪贴板 |
| 显示迷你窗口 | `Option + F` | 打开迷你查询窗口 |

### 恢复默认快捷键

在上表或[应用内快捷键](#应用内快捷键)中找到默认组合，点击对应操作的快捷键输入框，再按下该组合。
Return 查询和 Shift + Return 换行是查询输入框的内置操作。

- “设置 → 翻译”里有“输入翻译”“划词翻译”和“剪贴板翻译”。该页的“更多快捷键”里可以找到
  其他翻译快捷键和应用内快捷键。
- “设置 → 截图”里有“截图翻译”和“静默截图 OCR”。该页的“更多快捷键”里可以找到
  “截图 OCR”“剪贴板 OCR”和“显示 OCR 窗口”。

以下七个全局操作默认未设置快捷键：“剪贴板翻译”“划词翻译开关”“翻译并替换”“润色并替换”“截图 OCR”“剪贴板 OCR”和“显示 OCR 窗口”。应用内操作“将换行符替换为空格”默认也没有快捷键。

要恢复这八项中任一项的初始设置，请点击对应快捷键输入框右侧的清除按钮。

如果要恢复的组合已被 Easydict 中的其他操作占用，先清除或修改占用该组合的快捷键，再重新录入。

### 置顶常用语言

如果你经常在中文、英语和法语之间切换，打开“设置 → 翻译 → 常用语言”，点“添加语言”补齐缺少的语言，
再把这三种语言拖到列表顶部。源语言和目标语言菜单共用这个顺序，不影响自动翻译时的语言选择。

点语言旁的减号可将它移出常用列表。你仍可从“更多语言”中选择它，选中后它会暂时显示在一级菜单。
点“恢复默认”可还原默认列表，排在最前面的是当前设置的第一语言和第二语言。

## 系统权限

在“系统设置 → 隐私与安全性”中按需授权（重装或更换签名后可能需要重新授权）：

- **辅助功能**：划词取词与文本替换。
- **屏幕录制**：截图翻译与截图 OCR。
- **自动化**：配合浏览器或快捷指令时使用。

## 划词翻译

划词时默认不排除任何语言。要对某些语言隐藏查询图标，请在“设置 → 划词 → 图标触发条件 → 排除语言”中勾选一种或多种语言。选择“不排除任何语言”可清空列表。排除语言和最小字符长度只影响图标是否自动显示，不影响快捷键划词。

## 截图 OCR 与朗读

- **OCR**：默认使用 Apple Vision 在本机识别文字和二维码。在“设置 → 截图”中，可从已配置的服务中选择支持图片输入的模型，例如 OpenAI、Codex、Claude、Gemini、DeepSeek 或自定义 OpenAI 服务中的模型。使用远程服务时，截图会发送给该服务。模型可将公式识别为可编辑的 LaTeX。

静默截图 OCR 自动检测图片中的文字语言。即使翻译窗口的源语言设为英语，也可以直接截取中文。窗口内的 OCR 仍使用语言栏中选择的源语言。

## 语音朗读

打开「设置 → 翻译 → 语音朗读」，点音色旁的喇叭就能试听，不用先切换默认服务。[听听苏晴朗读中英文](https://github.com/user-attachments/assets/8d2c8291-068b-4dca-8ed0-5a481feb6034)。

- **离线朗读**：默认使用米粒 TTS（mili-tts），支持普通话、美式英语和中英混读。在「离线 AI 语音」下的「米粒 TTS」一栏可试听苏晴（默认）、林溪或陆川。主模型约 5 MB，首次使用时加载，播完即释放。
- **主备服务**：可选米粒 TTS、Apple、有道、Bing、Google 或百度。比如用有道读中文长句，开播前失败时让苏晴来读。英式英语和其他不支持的语言会跳过米粒 TTS。使用在线服务时，朗读文本会发送给该服务。
- **英语单词**：可以单独选有道读单词，让苏晴读句子。也可以跟随默认服务，选择美音或英音，并设置查词后是否自动播放。所有渠道都能调整语速（0.6–1.6 倍）。

![有道作为默认服务，米粒 TTS作为备用服务](../../../website/public/demos/speech-settings.png)

## 配置服务

打开“设置 → 服务”可添加、启停、排序服务，并为主窗口、悬浮窗口和迷你窗口分别勾选服务。完整服务清单与访问条件见[服务总览](./SERVICES.md)。

专题指南：[Apple Dictionary](./How-to-use-macOS-system-dictionary-in-Easydict.md) · [MDict](./How-to-use-MDict-in-Easydict.md) · [Apple 翻译](./How-to-use-macOS-system-translation-in-Easydict.md)

[命令行服务配置](./SERVICES.md#cli)

## 查询结果与收藏

AI 结果支持 Markdown。你可以复制结果、重试查询或折叠结果卡片。要收藏词条，请先在“设置 → 通用”中开启“收藏与历史记录”。

## 隐私

- **查询历史**默认关闭。开启“收藏与历史记录”后，Easydict 会记录查询历史。
- **诊断截图**默认在应用日志目录中保留最近 10 张。分享日志前，请检查是否含有敏感信息。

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
| `Command + Return` / `Command + Shift + Return` / `Command + Shift + D` | 使用 Google / 欧路 / Apple 词典查询 |

## 常见问题

- **划词时没有图标，但快捷键能用**：检查[划词翻译](#划词翻译)中的排除语言和最小字符长度。升级后会保留曾手动排除的语言。
- **划词或截图无效**：检查辅助功能 / 屏幕录制权限，授权后重启 Easydict；若目标应用禁止复制，改用截图翻译。
- **单个服务报错**：检查该服务是否启用，以及 API Key、CLI 登录或网络状态。
- **语言不支持**：不同服务的语种覆盖不同，可切换其他服务。
- **设置未生效**：退出并重新打开 Easydict，确认未同时运行多个版本。

### 划词翻译后段落连在一起

选中中间有空行的两段文字，按 `Option + D`，先查看 Easydict 输入框里的**原文**。

- **原文里的空行消失了。** 复制同一段选文，粘贴到纯文本编辑器里。如果空行还在，回到 Easydict。若输入翻译窗口未打开，先按 `Option + A` 打开。将复制的文字粘贴到输入框，替换之前的内容。如果粘贴后没有自动查询，再按 `Return`。反馈问题时，请注明选文所在的应用及版本，并说明直接复制能否保留空行。
- **原文里的空行还在。** 打开“设置 → 翻译 → 查询行为与文本处理”，在“查询文本处理”中检查是否启用了“将换行符替换为空格”。它只处理发给翻译服务的文本，不会改动输入框里的原文。如果已启用，请先关闭该选项，再清空查询窗口的输入框，然后重新选中同一段文字进行翻译。查询窗口固定时，如果跳过清空这一步，Easydict 可能会沿用按旧设置处理过的文本。翻译服务本身也可能调整译文排版。

## 进阶使用

### 命令行工具

在 **Easydict → 设置 → 通用 → 应用集成** 中打开「启用命令行工具」，然后在终端试试以下命令。

```sh
easydict translate 'Hello, world!' --to zh-Hans
easydict query "hello"
```

第一条命令直接输出译文，第二条打开查询窗口。若 `edict` 未被占用，也可以用它代替 `easydict`。
手动安装、故障排查和全部参数见[命令行工具参考](./CLI.md)。

### URL Scheme 与 PopClip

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
