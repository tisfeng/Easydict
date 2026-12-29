# Easydict 本地 HTTP 接口

[English](../en/HTTP_API.md) · [OpenAPI 3.0.3](../openapi.yaml) · [开启服务器](./GUIDE.md#本地-http-翻译接口) · [服务标识和授权](./SERVICES.md#http-翻译授权)

在「设置 → 通用 → 应用集成」开启 HTTP 服务器，保持 Easydict 运行。服务器只监听 `127.0.0.1`，默认地址为 `http://127.0.0.1:8080`。修改端口后关闭再开启服务器，将示例地址换成界面显示的监听地址。

| 方法和路径 | 用途 | 成功响应 | 需要单独授权 |
| --- | --- | --- | --- |
| [`POST /translate`](#post-translate) | 翻译或查词 | 完整 JSON | 是 |
| [`POST /streamTranslate`](#post-streamtranslate) | 流式翻译 | SSE | 是 |
| [`POST /detect`](#post-detect) | 识别语言 | JSON | 否 |
| [`POST /ocr`](#post-ocr) | 识别图片文字 | JSON | 否 |
| [`GET /selectedText`](#get-selectedtext) | 获取当前选中文字 | JSON | 否 |
| [`GET /`](#get-) | 检查服务器是否响应 | 纯文本 | 否 |

POST 请求使用 `Content-Type: application/json`。翻译和语言识别的整个请求体建议小于 16 KiB，OCR 小于 10 MiB。按 UTF-8 编码后的字节数计算，包含字段名、上下文或 Base64 编码的图片。

## 翻译授权和服务标识

1. 打开「设置 → 服务 → HTTP」，点「＋」添加服务，再开启该行开关。新列表为空，添加时默认关闭。关闭或移除会阻止后续请求。窗口中的开关独立生效。
2. 从该服务复制 JSON 请求体，原样使用区分大小写的 `serviceType`。例如 Google 翻译用 `Google`，内置 AI 用 `BuiltInAI`，Codex 用 `CodexCLI`。服务标识和显示名称可能不同。
3. 模型和账号与窗口中的同一实例共享。请在 Easydict 中配置凭据，使用 Codex 前先登录 CLI。自定义服务的基础项 `CustomOpenAI` 和每个 `CustomOpenAI#实例ID` 都要单独授权。改名保留标识，从最后一个窗口删除实例后旧标识失效。

本地接口无需令牌。能访问监听端口的应用都能使用已授权的服务，也能调用读取选区等接口。在线翻译可能将原文和上下文发送给服务商并消耗账号额度。

## 两个翻译接口的请求体

每次请求指定一个服务，`text` 是单个字符串。多段原文可用 `\n` 分隔，返回结果没有逐段对应的数组。可选字段传 `null` 与省略效果相同。

| 字段 | JSON 类型 | 必填或默认值 | 含义 |
| --- | --- | --- | --- |
| `text` | string | 必填 | 待翻译或查询的原文。 |
| `targetLanguage` | string | 必填 | 传服务支持的语言代码（如 `zh-Hans`），或传 `"auto"`、空字符串，按原文语言和 Easydict 的语言偏好自动选择目标语言。查词也要传。 |
| `serviceType` | string | 必填 | 已获 HTTP 授权的完整服务标识。 |
| `sourceLanguage` | string | 自动识别 | 已知原文语言时可直接传，如 `en`。 |
| `queryType` | integer | `0` | `0` 自动判断，`1` 翻译，`2` 查词，`4` 句子分析。每次选一个，具体能力取决于服务。 |
| `recordVocabulary` | boolean | `true` | 遵循生词本设置。`false` 仅跳过本次记录。 |
| `context` | string | 无 | 默认 AI 翻译提示词用它辅助选词，例如网页标题或相邻句子。 |
| `appleDictionaryNames` | string[] | 系统已启用的词典 | 仅 `/translate` 的 `AppleDictionary` 使用。按 macOS 词典名称选择，找不到的名称会跳过。 |

- 语言使用 BCP 47 标签。按完整代码、地区、文字系统、基础语言的顺序匹配。例如 `pt-BR` 保留地区，`en-US` 解析为 `en`，`zh-TW` 解析为 `zh-Hant`。无法识别的代码会映射为 `und`，服务可能拒绝该目标语言。
- 网页标题、字幕等短文本建议指定 `"queryType": 1`，避免 AI 自动进入查词模式。`context` 只对本次请求生效，生词本不保存它。空白上下文、自定义提示词、查词、句子分析及不支持上下文的服务不会用它辅助翻译。
- `recordVocabulary: true` 仍受用户设置和结果内容限制。流式请求只有正常结束且有译文时才尝试记录。

## POST /translate

返回 `200 application/json`。即使服务内部使用流式输出，此接口也会等到翻译完成。

```bash
curl -sS http://127.0.0.1:8080/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"Good morning.","targetLanguage":"zh-Hans","serviceType":"Google","recordVocabulary":false}'
```

```json
{"translatedText":"早上好。","sourceLanguage":"en"}
```

MDict 需先导入词典并授权。使用 `serviceType: "MDict"` 和 `queryType: 2` 查询，`translatedText` 只包含词条正文，不包含词典标题和原始 HTML。未命中或词条只有图片等无法提取文字的内容时，返回 HTTP 400。

`translatedText` 和 `sourceLanguage` 始终存在，分别为译文和实际使用的源语言代码。查词时译文可能为空字符串，请同时检查以下可选字段。

- `HTMLStrings` 是 Apple Dictionary 返回的 HTML 字符串数组，字段名区分大小写。
- `dictionaryEntry` 是结构化词条。服务提供哪些字段就读取哪些，示例如下。

```json
{
  "translatedText": "",
  "sourceLanguage": "en",
  "dictionaryEntry": {
    "parts": [{"part":"n.","means":["苹果"]}],
    "exchanges": [{"name":"复数","words":["apples"]}]
  }
}
```

| 词条字段 | 内容 |
| --- | --- |
| `phonetics` | 音标对象数组。每项有 `word`、`language`，可有 `value`、`speakURL`、`accent`，均为字符串。 |
| `parts`、`synonyms`、`antonyms`、`collocation` | 释义、同义词、反义词和搭配。各为对象数组，每项有字符串数组 `means` 和可选字符串 `part`。 |
| `exchanges` | 词形数组，每项有字符串 `name` 和字符串数组 `words`。 |
| `simpleWords` | 相关词数组，每项有字符串 `word`，可有字符串 `part` 和字符串数组 `means`。 |
| `tags`、`etymology` | 标签字符串数组、词源字符串。 |

## POST /streamTranslate

使用支持流式输出且已授权的服务。`curl -N` 可关闭输出缓冲。

```bash
curl -N -sS http://127.0.0.1:8080/streamTranslate \
  -H 'Content-Type: application/json' \
  -d '{"text":"They have long trunks.","sourceLanguage":"en","targetLanguage":"zh-Hans","serviceType":"CodexCLI","queryType":1,"recordVocabulary":false,"context":"We are watching elephants."}'
```

先检查 HTTP 状态码。开启流之前的错误按[错误处理](#错误处理)读取 JSON。成功时返回 `200 text/event-stream`，每个事件是一行 `data: ` 加 JSON，以空行结束。下面用两个事件演示一段译文。

```text
data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1700000000,"model":"example","choices":[{"index":0,"delta":{"content":"它们"}}]}

data: {"id":"chatcmpl-2","object":"chat.completion.chunk","created":1700000001,"model":"example","choices":[{"index":0,"delta":{"content":"有长长的鼻子。"}}]}

```

1. 网络分块可能截断一个字符或包含多个事件。先按 UTF-8 解码，再按空行切分。
2. 若事件顶层有字符串 `error`，则流中发生错误。此时 `choices[0].delta.content` 也可能是错误消息，不能当成译文。
3. 按顺序拼接 `choices[0].delta.content`，跳过没有文本的事件。读取到响应体结束即可，服务端不会额外发送 `[DONE]`。连接异常中断时，已有译文可能不完整。

以下 JavaScript 示例可保存为 `translate.mjs`，用 Node.js 22 或更高版本运行 `node translate.mjs`。

```js
const response = await fetch("http://127.0.0.1:8080/streamTranslate", {
  method: "POST",
  headers: { "Content-Type": "application/json" },
  body: JSON.stringify({
    text: "They have long trunks.",
    sourceLanguage: "en",
    targetLanguage: "zh-Hans",
    serviceType: "CodexCLI",
    queryType: 1,
    recordVocabulary: false,
    context: "We are watching elephants."
  })
})
if (!response.ok) throw new Error(await response.text())

let buffer = ""
let translation = ""
for await (const chunk of response.body.pipeThrough(new TextDecoderStream())) {
  buffer += chunk
  const events = buffer.split(/\r?\n\r?\n/)
  buffer = events.pop()
  for (const event of events) {
    if (!event.startsWith("data:")) continue
    const data = JSON.parse(event.slice(5))
    if (typeof data.error === "string") throw new Error(data.error)
    translation += data.choices[0]?.delta.content ?? ""
  }
}
if (buffer.trim()) throw new Error("Incomplete SSE event")
console.log(translation)
```

## POST /detect

请求只需字符串 `text`。成功时返回 `200` 和识别出的源语言代码。

```bash
curl -sS http://127.0.0.1:8080/detect \
  -H 'Content-Type: application/json' -d '{"text":"Good morning."}'
```

```json
{"sourceLanguage":"en"}
```

## POST /ocr

必填的 `imageData` 是图片文件字节的 Base64 字符串，去掉 `data:image/png;base64,` 等前缀。可选的 `sourceLanguage` 指定原文语言，省略时自动识别。以下 Python 3 示例读取当前目录的 `sample.png`。

```python
import base64
import json
from pathlib import Path
from urllib.request import Request, urlopen

body = {"imageData": base64.b64encode(Path("sample.png").read_bytes()).decode("ascii"),
        "sourceLanguage": "en"}
request = Request("http://127.0.0.1:8080/ocr", data=json.dumps(body).encode(),
                  headers={"Content-Type": "application/json"})
with urlopen(request, timeout=60) as response:
    print(json.load(response)["ocrText"])
```

成功时返回 `200`，其中 `ocrText` 是合并后的文字，`sourceLanguage` 是源语言代码。

```json
{"ocrText":"Hello","sourceLanguage":"en"}
```

## GET /selectedText

无需请求体。请求时会尝试读取前台应用的当前选区，可先延迟几秒再切换应用并选中文字。读取能力取决于应用和 macOS 辅助功能权限。

```bash
sleep 3 && curl -sS http://127.0.0.1:8080/selectedText
```

成功时返回 `200` 和 `{"selectedText":"Hello"}`。未取得文字时，响应可能是 `{}`，请允许 `selectedText` 缺失。

## GET /

无需请求体。运行 `curl -sS http://127.0.0.1:8080/`，预期返回 `200 text/plain` 和 `Hello, Welcome to Easydict server!`。这只能确认服务器可访问，翻译授权和账号仍需单独检查。

## 错误处理

普通 HTTP 错误返回 JSON，例如 `{"error":true,"reason":"Not Found"}`。`reason` 可能随语言和服务变化。建议先判断状态码，授权错误再匹配固定值 `http_service_disabled`。

| 状态码 | 排查方法 |
| --- | --- |
| `400` | 检查必填字段、类型和完整服务标识。已授权的非流式服务请改用 `/translate`。查询失败也可能返回 400，详见 `reason`。 |
| `403` | 服务标识有效，但未授权。在 HTTP 列表添加并开启 `serviceType` 指定的实例。 |
| `404` | 核对 HTTP 方法、路径和大小写，例如 `POST /streamTranslate`。 |
| `413` | 缩短原文或上下文，或缩小图片。按整个 JSON 请求体计量。 |
| `415` | 检查请求头，发送 JSON 时设置 `Content-Type: application/json`。 |
| `500` | 服务器处理请求时遇到其他错误。检查服务配置、系统权限和网络。 |

两个翻译接口都会在启动翻译前检查授权。以下是 Google 已注册但未授权时的 `403` 响应。

```json
{
  "error": true,
  "reason": "http_service_disabled",
  "serviceType": "Google",
  "message": "HTTP access is disabled for Google. Enable it in Settings > Services > HTTP."
}
```
