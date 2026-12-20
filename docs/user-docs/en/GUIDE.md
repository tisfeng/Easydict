# Easydict Usage Guide

Easydict is a macOS dictionary and translation app supporting typed input, text selection, screenshot OCR, text-to-speech, and a wide range of dictionary, translation, and AI services.

## Installation

Requires macOS 13.0 or later (macOS 11/12 users can use [2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2)).

- **Homebrew (recommended)**: `brew install --cask easydict`
- **Manual**: download the latest release from [GitHub Releases](https://github.com/tisfeng/Easydict/releases).

### Developer build

The project uses Swift Package Manager. We recommend Xcode 27, which requires a Mac with Apple
silicon running macOS Tahoe 26.6 or later. Xcode 26.6 fails in `actool` when it compiles the app icons.

See [Contributing Guide](../../../CONTRIBUTING.md#开始开发) for source builds and local signing setup.

## Quick start

| Action | Default shortcut | Description |
| --- | --- | --- |
| Input translation | `Option + A` | Open the input window and press Return to query |
| Mouse selection | None | Select text, then hover over or click the lookup icon |
| Selection translation | `Option + D` | Translate the currently selected text |
| Screenshot translation | `Option + S` | Capture an area, recognize text, and translate |
| Silent screenshot OCR | `Option + Shift + S` | Recognize text from an area and copy to clipboard |
| Show mini window | `Option + F` | Open the mini query window |

Customize global shortcuts (including clipboard translation and translate/polish-and-replace) in Settings → Translation → More Shortcuts and Settings → Screenshot → More Shortcuts.

By default, the lookup icon can appear for any language. To hide it for one or more languages, check them under Settings → Selection → Icon Trigger Conditions → **Excluded languages**. Choose **No exclusions** to clear the list. The language and minimum length filters apply only to the icon. The selection shortcut ignores both filters.

## Permissions

Grant permissions as needed under System Settings → Privacy & Security (rebuilding or re-signing may require re-granting):

- **Accessibility**: read selected text and perform text replacement.
- **Screen Recording**: screenshot translation and OCR.
- **Automation**: control browsers or Shortcuts when used.

## OCR and text to speech

- **OCR**: uses Apple Vision OCR by default (including QR codes). In Settings → Screenshot, you can enable Youdao fallback or switch to a vision-capable OpenAI / Codex model (math formulas are kept as editable LaTeX).
- **TTS**: supports Apple, Baidu, Bing, Google, and Youdao; configure default voice and auto-play in TTS settings.

## Service settings

Open Settings → Services to add, enable, reorder, and assign services separately for the main, floating, and mini windows. See [Services Overview](./SERVICES.md) for the full list.

Dictionary guides: [Apple Dictionary](./How-to-use-macOS-system-dictionary-in-Easydict.md) · [MDict](./How-to-use-MDict-in-Easydict.md) · [Apple Translate](./How-to-use-macOS-system-translation-in-Easydict.md)

### Local CLI services

Use locally authenticated AI CLIs without a separate API key. General steps: install and sign in to the CLI in your terminal → add the service in Settings → Services → confirm the detected CLI path and click Validate. Refresh and pick models or reasoning tiers in settings.

#### Codex translation

Install and authenticate the local `codex` CLI (replaces the retired built-in ChatGPT sign-in).

#### GitHub Copilot translate

Install an ACP-capable `copilot` CLI (e.g. `brew install --cask copilot-cli`) and run `copilot login`. Translations run in an isolated environment without saving conversation history.

#### Antigravity translation

Install an ACP-capable `agy` CLI and sign in with `agy` or `agy acp --login`. Translations run in an isolated environment without polluting your local Antigravity history.

## Privacy and results

- Enable **Favorites & History** in Settings → General (off by default) to record query history and add/view favorites; up to 10 recent diagnostic screenshots are retained automatically in the app log directory.
- AI responses render Markdown; results support favorites, copy, retry, and collapse.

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
| `Command + Return` / `Shift + Return` / `Shift + D` | Look up in Google / Eudic / Apple Dictionary |

## URL scheme and PopClip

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

## Troubleshooting

- **No icon for English text, but `Option + D` works?** Easydict keeps any language you manually excluded before upgrading. Under Settings → Selection → Icon Trigger Conditions → **Excluded languages**, uncheck **English** if it's selected. If only short words are affected, lower **Minimum character length**.
- **Selection or screenshot not working**: check Accessibility / Screen Recording permission and restart Easydict; use screenshot OCR when an app blocks copying.
- **Single service failing**: check that it is enabled, along with its API key, CLI login, or network.
- **Unsupported language**: language coverage varies by provider; try another service.
- **Settings not applying**: quit and reopen Easydict, and ensure only one copy is running.

## Contributing

[Contributing Guide](../../../CONTRIBUTING.md) · [How to translate Easydict](./How-to-translate-Easydict.md) · [GitHub Issues](https://github.com/tisfeng/Easydict/issues)
