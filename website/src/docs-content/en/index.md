---
title: "Easydict Usage Guide"
---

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

Customize global shortcuts (including clipboard translation and translate/polish-and-replace) in Settings → Translation → More Shortcuts and Settings → Screenshot → More Shortcuts.

## Permissions

Grant permissions as needed under System Settings → Privacy & Security (reinstalling the app may require re-granting):

- **Accessibility**: read selected text and perform text replacement.
- **Screen Recording**: screenshot translation and OCR.
- **Automation**: control browsers or Shortcuts when used.

## Selection translation

By default, the lookup icon can appear for any language. To hide it for one or more languages, check them under Settings → Selection → Icon Trigger Conditions → **Excluded languages**. Choose **No exclusions** to clear the list. The language and minimum length filters apply only to the icon. The selection shortcut ignores both filters.

## OCR and text to speech

- **OCR**: Apple Vision reads text and QR codes on your Mac by default. To extract formulas as editable LaTeX, open Settings → Screenshot and choose a configured service such as OpenAI, Codex, Claude, Gemini, DeepSeek, or a custom OpenAI service. The selected model must accept images. Remote services receive your screenshot.

## Speech

Open **Settings → Translation → Speech** and click the speaker beside a voice to preview it without changing your default service. [Listen to Suqing read Chinese and English](https://github.com/user-attachments/assets/8d2c8291-068b-4dca-8ed0-5a481feb6034).

- **Offline speech** uses the built-in Mili TTS model by default. It reads Mandarin, US English, or both in one sentence. Under **Offline AI Speech**, use the **Mili TTS** row to preview Suqing (the default), Linxi, or Luchuan. The main model takes about 5 MB on disk, loads on demand, and is released after playback.
- **Default and fallback services** can be Mili TTS, Apple, Youdao, Bing, Google, or Baidu. For example, if Youdao fails before playback, Suqing can read the passage instead. Easydict skips Mili TTS for British English and unsupported languages. Online services receive the text they read.
- **English words** can use a separate service. Try Youdao for individual words and Suqing for sentences, or choose **Use Default Service**. You can also choose an accent, turn on automatic word playback, and adjust the speech rate from 0.6× to 1.6× across services.

![Speech settings with Youdao as the default and Mili TTS as the fallback](/demos/speech-settings.png)

## Service settings

Open Settings → Services to add, enable, reorder, and assign services separately for the main, floating, and mini windows. See [Services Overview](/docs/services/) for the full list.

Setup guides: [Apple Dictionary](/docs/apple-dictionary/) · [MDict](/docs/mdict/) · [Apple Translate](/docs/apple-translate/)

[Set up CLI services](/docs/services/#cli)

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

## Advanced usage

### Command line tool

Turn on **Enable command line tool** in **Easydict → Settings → General → Integrations**.
Translate a word or extract and translate text from an image in Terminal.
Replace `example.png` with the path to your image.

```sh
easydict translate hi --to zh-Hans
easydict ocr example.png --translate
```

Use `easydict` if another program already uses the short name `edict`.
See the [CLI guide](/docs/cli/) for more examples.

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
