# Easydict local HTTP API

[简体中文](../zh/HTTP_API.md) · [OpenAPI 3.0.3](../openapi.yaml) · [Server setup](./GUIDE.md#local-http-translation-api) · [Service IDs and access](./SERVICES.md#http-translation-access)

Enable the HTTP server in Settings → General → App Integrations and keep Easydict running. The server listens only on `127.0.0.1` and defaults to `http://127.0.0.1:8080`. After changing the port, turn the server off and back on. Replace the address in the examples with the listening address shown in settings.

| Method and path | Purpose | Success response | Separate service access |
| --- | --- | --- | --- |
| [`POST /translate`](#post-translate) | Translate or look up a word | Complete JSON result | Required |
| [`POST /streamTranslate`](#post-streamtranslate) | Stream a translation | SSE | Required |
| [`POST /detect`](#post-detect) | Detect a language | JSON | No |
| [`POST /ocr`](#post-ocr) | Read text from an image | JSON | No |
| [`GET /selectedText`](#get-selectedtext) | Read the current selection | JSON | No |
| [`GET /`](#get-) | Check server availability | Plain text | No |

Send POST requests with `Content-Type: application/json`. Keep the entire request body below 16 KiB for translation and detection, or 10 MiB for OCR. Count UTF-8 bytes, including field names, context, and any Base64 image data.

## Translation access and service IDs

1. Open Settings → Services → HTTP. Click + to add a service, then turn on its switch. A new list is empty and newly added services are off. Disabling or removing a service blocks subsequent requests. Window switches work independently.
2. Copy the JSON request from the service settings. Use the exact, case-sensitive `serviceType`. For example, Google Translate uses `Google`, Built-in AI uses `BuiltInAI`, and Codex uses `CodexCLI`. Display names can differ from IDs.
3. Each instance shares its model and account with the same instance in query windows. Configure credentials in Easydict and sign in to the CLI before using Codex. Grant access separately to `CustomOpenAI` and each `CustomOpenAI#instanceID`. Renaming an instance preserves its ID. Removing it from the last window invalidates that ID.

The local API requires no token. Any app that can reach the port can use authorized services and read the current selection. Online translation can send text and context to a provider and consume account quota.

## Shared translation request

Choose one service per request. Send `text` as a single string. You can separate paragraphs with `\n`, but the response has no per-paragraph array. Passing `null` for an optional field has the same effect as omitting it.

| Field | JSON type | Required or default | Meaning |
| --- | --- | --- | --- |
| `text` | string | Required | Text to translate or look up. |
| `targetLanguage` | string | Required | Use a supported language code such as `zh-Hans`. Pass `"auto"` or an empty string to choose the target from the source language and Easydict’s language preferences. Required even for dictionary lookups. |
| `serviceType` | string | Required | Full service ID authorized for HTTP. |
| `sourceLanguage` | string | Auto-detect | Specify a known source language such as `en` to skip detection. |
| `queryType` | integer | `0` | Choose one mode. `0` selects automatically, `1` translates, `2` looks up words, and `4` analyzes sentences. Support varies by service. |
| `recordVocabulary` | boolean | `true` | Follow notebook settings. Use `false` to skip recording this request. |
| `context` | string | None | Background for word choice in the default AI translation prompt, such as a page title or adjacent sentence. |
| `appleDictionaryNames` | string[] | Active system dictionaries | Only used by `AppleDictionary` on `/translate`. Supply macOS dictionary names. Unrecognized names are skipped. |

- Languages use BCP 47 tags. Easydict checks the full code, then region, script, and base language. For example, `pt-BR` retains its region, `en-US` resolves to `en`, and `zh-TW` to `zh-Hant`. Unrecognized codes map to `und`, which a service may reject as a target language.
- For short titles and subtitles, use `"queryType": 1` to avoid automatic AI dictionary lookups. `context` applies only to this request and stays out of the notebook. Blank context has no effect. Custom prompts, dictionary lookups, sentence analysis, and services without context support ignore it.
- With `recordVocabulary: true`, recording still depends on settings and result content. A stream must finish normally with translated text to qualify.

## POST /translate

Returns `200 application/json`. This endpoint waits for the complete result even when the underlying service streams.

```bash
curl -sS http://127.0.0.1:8080/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"Good morning.","targetLanguage":"zh-Hans","serviceType":"Google","recordVocabulary":false}'
```

```json
{"translatedText":"早上好。","sourceLanguage":"en"}
```

For MDict, import a dictionary and grant HTTP access first. Use `serviceType: "MDict"` and `queryType: 2`. The `translatedText` field contains plain entry text without dictionary titles or raw HTML. Missing entries and entries without readable text, such as image-only definitions, return HTTP 400.

`translatedText` and `sourceLanguage` always contain strings for the translation and the resolved source language code. Dictionary results can have an empty `translatedText`. Check these optional fields as well.

- `HTMLStrings` is an array of HTML strings from Apple Dictionary. Preserve the capitalization.
- `dictionaryEntry` contains structured word data. Read only the fields present in the result. Here is an example.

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

| Entry field | Contents |
| --- | --- |
| `phonetics` | Array of objects with `word` and `language`, plus optional `value`, `speakURL`, and `accent`. All are strings. |
| `parts`, `synonyms`, `antonyms`, `collocation` | Definitions, synonyms, antonyms, and collocations. Each is an array of objects with a `means` string array and an optional `part` string. |
| `exchanges` | Array of inflections, each with a `name` string and a `words` string array. |
| `simpleWords` | Array of related words, each with a `word` string, an optional `part` string, and an optional `means` string array. |
| `tags`, `etymology` | Array of tag strings and a string describing the word's origin. |

## POST /streamTranslate

Choose an authorized streaming service. Use `curl -N` to disable output buffering.

```bash
curl -N -sS http://127.0.0.1:8080/streamTranslate \
  -H 'Content-Type: application/json' \
  -d '{"text":"They have long trunks.","sourceLanguage":"en","targetLanguage":"zh-Hans","serviceType":"CodexCLI","queryType":1,"recordVocabulary":false,"context":"We are watching elephants."}'
```

Check the HTTP status first. Before the stream starts, read failures as JSON using the [error handling guide](#error-handling). Success returns `200 text/event-stream`. Each event contains one `data: ` line with JSON followed by a blank line. These two events form one translation.

```text
data: {"id":"chatcmpl-1","object":"chat.completion.chunk","created":1700000000,"model":"example","choices":[{"index":0,"delta":{"content":"它们"}}]}

data: {"id":"chatcmpl-2","object":"chat.completion.chunk","created":1700000001,"model":"example","choices":[{"index":0,"delta":{"content":"有长长的鼻子。"}}]}

```

1. A network chunk may split a character or contain several events. Decode UTF-8 incrementally, then split on blank lines.
2. A top-level `error` string signals a failure during streaming. Check it first because `choices[0].delta.content` can contain the same error message.
3. Concatenate `choices[0].delta.content` in order, skipping events without text. Read until the response body ends. Easydict does not append `[DONE]`. An interrupted connection can leave a partial translation.

Save this JavaScript example as `translate.mjs` and run `node translate.mjs` with Node.js 22 or later.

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

Send a `text` string. A successful response returns `200` and the detected language code.

```bash
curl -sS http://127.0.0.1:8080/detect \
  -H 'Content-Type: application/json' -d '{"text":"Good morning."}'
```

```json
{"sourceLanguage":"en"}
```

## POST /ocr

Send the image file bytes as a Base64 string in the required `imageData` field. Omit any prefix such as `data:image/png;base64,`. The optional `sourceLanguage` defaults to automatic detection. This Python 3 example reads `sample.png` from the current directory.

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

Success returns `200` with the merged text in `ocrText` and the source language code in `sourceLanguage`.

```json
{"ocrText":"Hello","sourceLanguage":"en"}
```

## GET /selectedText

Send no request body. Easydict tries to read the frontmost app's selection at request time. The delay below gives you time to switch apps and select text. Results depend on the app and macOS Accessibility permissions.

```bash
sleep 3 && curl -sS http://127.0.0.1:8080/selectedText
```

Success returns `200` with a body such as `{"selectedText":"Hello"}`. If no text is available, the response can be `{}`. Treat `selectedText` as optional.

## GET /

Send no request body. Run `curl -sS http://127.0.0.1:8080/` and expect `200 text/plain` with `Hello, Welcome to Easydict server!`. This confirms that the server is reachable. Check translation access and account setup separately.

## Error handling

HTTP errors normally return JSON, for example `{"error":true,"reason":"Not Found"}`. The text of `reason` can vary by language and service. Check the status code first. For authorization errors, match the stable value `http_service_disabled`.

| Status | What to check |
| --- | --- |
| `400` | Check required fields, types, and the full service ID. For an authorized service without streaming, use `/translate`. Query failures can also return 400. Inspect `reason`. |
| `403` | The ID is valid but lacks HTTP access. Add and enable the instance identified by `serviceType` in the HTTP list. |
| `404` | Check the method, path, and capitalization, for example `POST /streamTranslate`. |
| `413` | Shorten the source or context, or reduce the image size. The limit applies to the entire JSON body. |
| `415` | Check request headers. Use `Content-Type: application/json` when sending JSON. |
| `500` | The server encountered another error. Check service configuration, system permissions, and connectivity. |

Both translation endpoints check access before translation starts. Here is a `403` response for a registered Google service without HTTP access.

```json
{
  "error": true,
  "reason": "http_service_disabled",
  "serviceType": "Google",
  "message": "HTTP access is disabled for Google. Enable it in Settings > Services > HTTP."
}
```
