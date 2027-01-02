# Easydict Usage Guide

Easydict is a macOS dictionary and translation app supporting typed input, text selection, screenshot OCR, text-to-speech, and a wide range of dictionary, translation, and AI services.

## Installation

Requires macOS 14 or later. Download [2.31.0](https://github.com/tisfeng/Easydict/releases/tag/2.31.0) for macOS 13 or [2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2) for macOS 11 and 12.

- **Homebrew (recommended)**: `brew install --cask easydict`
- **Manual**: download the latest release from [GitHub Releases](https://github.com/tisfeng/Easydict/releases).

## Quick start

| Action | Default shortcut | Description |
| --- | --- | --- |
| Input translation | `Option + A` | Open the input window and press Return to query |
| Mouse selection | None | Select text, then hover over or click the lookup icon |
| Selection translation | `Option + D` | Translate the currently selected text |
| Screenshot translation | `Option + S` | Capture an area, recognize text, and translate |
| Silent screenshot OCR | `Option + Shift + S` | Recognize text from an area and copy to clipboard |
| Show mini window | `Option + F` | Open the mini query window |

### Restore a shortcut

Use the default combinations in the table above and in [In-app shortcuts](#in-app-shortcuts) to
restore a shortcut you changed. Click its shortcut field and press the default combination.
Return to query and Shift + Return to insert a new line are built into the query input.

- **Settings → Translation** has **Type to Translate**, **Translate Selection**, and **Translate Clipboard Contents**.
  Open **More Shortcuts** on that page for the other translation shortcuts and the in-app shortcuts.
- **Settings → Screenshot** has the screenshot translation and silent screenshot OCR shortcuts.
  Open **More Shortcuts** on that page for **Screenshot OCR**, **Clipboard OCR**, and **Show OCR Window**.

Seven global actions have no default shortcut: **Translate Clipboard Contents**, **Toggle Selection Translation**,
**Translate and Replace**, **Polish and Replace**, **Screenshot OCR**, **Clipboard OCR**, and
**Show OCR Window**. The in-app action **Replace newline with space** also has no default shortcut.

To restore any of these eight actions, click the clear button at the right end of its shortcut field.

If another Easydict action already uses the combination you want, clear or reassign that action
first. Then record the combination for the action you are restoring.

### Pin common languages

If you often switch between Chinese, English, and French, open **Settings → Translation → Common Languages**.
Click **Add Language** to add any that are missing, then drag the three languages to the top of the list.
The source and target menus share this order. Automatic translation still uses your language preferences.

Click the minus button next to a language to remove it from the list. You can still select it from
**More Languages**. It appears in the main menu while selected. Click **Restore Defaults** to restore
the default list with your current first and second languages at the top.

## Permissions

Grant permissions as needed under System Settings → Privacy & Security (reinstalling the app may require re-granting):

- **Accessibility**: read selected text and perform text replacement.
- **Screen Recording**: screenshot translation and OCR.
- **Automation**: control browsers or Shortcuts when used.

## Selection translation

By default, the lookup icon can appear for any language. To hide it for one or more languages, check them under Settings → Selection → Icon Trigger Conditions → **Excluded languages**. Choose **No exclusions** to clear the list. The language and minimum length filters apply only to the icon. The selection shortcut ignores both filters.

## OCR and text to speech

- **OCR**: Apple Vision recognizes text and QR codes on your Mac by default. In Settings → Screenshot, you can choose a configured service with an image-capable model, such as OpenAI, Codex, Claude, Gemini, DeepSeek, or a custom OpenAI service. These models can extract formulas as editable LaTeX. If you choose a remote service, Easydict sends the screenshot to that service.

Silent Screenshot OCR automatically detects the language of the text in the image. For example, you can capture Chinese text even when the translation window is set to English. OCR in the translation window still uses the source language selected in the language bar.

## Speech

Open **Settings → Translation → Speech** and click the speaker beside a voice to preview it without changing your default service. [Listen to Suqing read Chinese and English](https://github.com/user-attachments/assets/8d2c8291-068b-4dca-8ed0-5a481feb6034).

- **Offline speech** uses the built-in Mili TTS model by default. It reads Mandarin, US English, or both in one sentence. Under **Offline AI Speech**, use the **Mili TTS** row to preview Suqing (the default), Linxi, or Luchuan. The main model takes about 5 MB on disk, loads on demand, and is released after playback.
- **Default and fallback services** can be Mili TTS, Apple, Youdao, Bing, Google, or Baidu. For example, if Youdao fails before playback, Suqing can read the passage instead. Easydict skips Mili TTS for British English and unsupported languages. Online services receive the text they read.
- **English words** can use a separate service. Try Youdao for individual words and Suqing for sentences, or choose **Use Default Service**. You can also choose an accent, turn on automatic word playback, and adjust the speech rate from 0.6× to 1.6× across services.

![Speech settings with Youdao as the default and Mili TTS as the fallback](../../../website/public/demos/speech-settings.png)

## Service settings

Open Settings → Services to add, enable, reorder, and assign services separately for the main, floating, and mini windows. See [Services Overview](./SERVICES.md) for the full list.

Setup guides: [Apple Dictionary](./How-to-use-macOS-system-dictionary-in-Easydict.md) · [MDict](./How-to-use-MDict-in-Easydict.md) · [Apple Translate](./How-to-use-macOS-system-translation-in-Easydict.md)

[Set up CLI services](./SERVICES.md#cli)

## Results and favorites

AI results support Markdown. You can copy a result, retry a query, or collapse a result card. To save entries, turn on Favorites & History in Settings → General.

## Privacy

- **Query history** is off by default. Turning on Favorites & History also records your queries.
- **Diagnostic screenshots** are saved separately in the app log folder by default. Easydict keeps the last 10. Check for sensitive information before sharing logs.

## In-app shortcuts

Active when an Easydict window is focused:

| Shortcut | Action |
| --- | --- |
| `Return` / `Shift + Return` | Query / insert newline |
| `Command + K` / `Command + Shift + K` | Clear input / clear input and results |
| `Command + Shift + C` / `Command + Shift + J` | Copy query / copy first result |
| `Command + I` / `Command + S` / `Command + R` | Focus input / speak query / re-query |
| `Command + T` / `Command + P` / `Command + Y` | Swap languages / pin window / hide window |
| `Command + Keypad +/-` | Adjust result font size |
| `Command + Return` / `Command + Shift + Return` / `Command + Shift + D` | Look up in Google / Eudic / Apple Dictionary |

## Troubleshooting

- **The selection shortcut works but no icon appears**. Check the [language and length filters](#selection-translation). Languages you previously excluded stay excluded after an upgrade.
- **Selection or screenshot not working**: check Accessibility / Screen Recording permission and restart Easydict; use screenshot OCR when an app blocks copying.
- **Single service failing**: check that it is enabled, along with its API key, CLI login, or network.
- **Unsupported language**: language coverage varies by provider; try another service.
- **Settings not applying**: quit and reopen Easydict, and ensure only one copy is running.

### Paragraphs run together after selection

Select two paragraphs separated by a blank line, press `Option + D` and check the **original text** in Easydict.

- **The blank line is missing from the input.** Copy the same selection and paste it into a plain text editor. If the blank line survives, return to Easydict. If the input window is closed, press `Option + A` (**Type to Translate**) to open it. Paste over the previous text, then press `Return` if translation does not start automatically. When reporting the problem, include the source app and version, and say whether direct copying preserved the break.
- **The input still has the blank line.** In Settings → Translation → Query Behavior & Text Processing, look for **Replace line breaks with spaces** under **Query Text Processing**. It changes the text sent for translation while leaving the input intact. If it's on, turn it off and clear the input in the query window before selecting and translating the same passage again. A pinned window can otherwise reuse text processed with the previous setting. Translation services may also reformat the result.

## Advanced usage

### Command line tool

Turn on **Enable command line tool** in **Easydict → Settings → General → Integrations**.
Try these commands in Terminal.

```sh
easydict translate 'Hello, world!' --to zh-Hans
easydict query "hello"
```

The first command prints a translation. The second opens the lookup window. You can use
`edict` as a shortcut if that name was available during setup. See the [CLI reference](./CLI.md)
for manual installation, troubleshooting, and all options.

### URL scheme and PopClip

Trigger a query from another app (`text` must be URL-encoded):

```text
easydict://query?text=hello%20world
```

[PopClip](https://www.popclip.app/) AppleScript extension:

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

## Local HTTP translation API

To build a client, see the [HTTP API reference](./HTTP_API.md) or import the [OpenAPI specification](../openapi.yaml). The reference covers request fields, streaming responses, error handling, and runnable examples.

1. Open Settings → General → App Integrations, enable the HTTP server and keep Easydict running. The default port is `8080`. After editing it, turn the server off and back on. Use the displayed listening address.
2. Click Manage HTTP translation services or open Settings → Services → HTTP. Click + to add a service, such as Google for the example below, then turn on its switch. Any app that can reach the port can use allowed services. Online calls may consume account quota.
3. Select a service to check its model and credentials. Copy the URL and JSON body or run the copied cURL command in Terminal. Copying sends no request. Read the translation from `translatedText` in the `POST /translate` response.

```bash
curl http://127.0.0.1:8080/translate \
  -H 'Content-Type: application/json' \
  -d '{"text":"Good morning.","targetLanguage":"zh-Hans","serviceType":"Google","recordVocabulary":false}'
```

- Supply the original `text`, `targetLanguage` and `serviceType`. Omit `sourceLanguage` for automatic detection.
- Easydict prefers an exact match for supported language tags such as `pt-BR`. Regional tags such as `en-US` and `zh-TW` resolve to `en` and `zh-Hant`, respectively.
- Set `recordVocabulary` to `false` to skip the vocabulary notebook for this request. Omitting it or setting it to `true` respects the user's notebook settings.
- `POST /translate` waits for the complete translation and returns one JSON response. To use the built-in AI, change `serviceType` to `"BuiltInAI"` in the example and add `"queryType": 1` to translate short phrases instead of looking them up in a dictionary.
- Both translation endpoints accept an optional `context` string. With the default AI translation prompt, supply a title or surrounding text to clarify ambiguous words. For example, when translating `"They have long trunks."`, add `"context": "We are watching elephants."`. The model is asked to translate only `text`. Online AI providers receive the context for this request. The vocabulary notebook excludes it.
- Omitting `context` or passing a blank string preserves the original behavior. Custom prompts, dictionary lookups, sentence analysis and services without context support ignore this field.
- To receive incremental results from a streaming service, send the same fields to `POST /streamTranslate` and read server-sent events (SSE). Online providers receive the original text.

### Access and troubleshooting

- HTTP 403 with `reason: "http_service_disabled"` means the server is running but the requested translation service lacks HTTP access. Both endpoints return JSON, and `/streamTranslate` does not start an SSE stream. Check the full service ID in `serviceType` and follow the instructions in `message` to add and enable that service under Settings → Services → HTTP.
- For HTTP 400, check the exact ID and request fields. Codex uses `CodexCLI` and requires CLI sign-in. Streaming requires a service that supports SSE.
- New installations and upgrades from the old permissions list start with an empty HTTP list. Add and enable the services you need, even if the server was already on. Services you added manually keep their switch settings. If the record cannot be read, translation is blocked until you reset permissions and select services again.
- Revoking access blocks new translations. It cannot recall content already sent. Restarting the server preserves your choices. Only the server switch controls `/ocr`, `/detect` and `/selectedText`. See [service access and shared settings](./SERVICES.md#http-translation-access).
