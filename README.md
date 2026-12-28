<p align="center">
  <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/icon_512x512@2x.png" height="256">
  <h1 align="center">Easydict</h1>
  <h4 align="center"> Easy to look up words or translate text</h4>
<p align="center"> 
<a href="https://github.com/tisfeng/easydict/blob/main/LICENSE">
<img src="https://img.shields.io/github/license/tisfeng/easydict"
            alt="License"></a>
<a href="https://github.com/tisfeng/Easydict/releases">
<img src="https://img.shields.io/github/downloads/tisfeng/easydict/total.svg"
            alt="Downloads"></a>
<a href="https://img.shields.io/badge/-macOS-black?&logo=apple&logoColor=white">
<img src="https://img.shields.io/badge/-macOS-black?&logo=apple&logoColor=white"
            alt="macOS"></a>  
</p>

<div align="center">
<a href="./README_ZH.md">中文</a> &nbsp;&nbsp;|&nbsp;&nbsp; <a href="./README.md">English</a> &nbsp;&nbsp;|&nbsp;&nbsp; <a href="https://easydict.app/">Website</a>
</div>

## Easydict

Easydict is a free, open-source dictionary and translator for macOS.

It works out of the box and detects the language automatically. Type a word, select a passage, or use OCR to capture text on screen to compare definitions, translations, and AI explanations in one window.

Choose from **over 20 services**, including Apple Dictionary, MDict, Youdao Dictionary, Apple Translate, DeepL, Google, Bing, OpenAI, Gemini, Claude, and DeepSeek. You can also run local models with Ollama or connect command-line tools such as Codex and Claude Code.

[Explore all services](./docs/user-docs/en/SERVICES.md) · [User guide](./docs/user-docs/en/GUIDE.md) · [Official website](https://easydict.app/)

![Log](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/Log-1688378715.png)

> [!NOTE]
> **🙋 Looking for Contributors**
>
> As Easydict grows, we're getting more issues and pull requests. We'd love your help answering questions, reproducing bugs, discussing feature requests, reviewing PRs, and testing changes.
>
> You don't need to write code to contribute. Developers, product managers, UI/UX designers, and enthusiastic users are all welcome.
>
> [Learn how to get involved](https://github.com/tisfeng/Easydict/issues/1475)

<table>
    <td> <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-05-28_16.32.18-1685262784.png">
    <td> <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-05-28_16.32.26-1685262803.png">
</table>

## Features

- 🚀 Automatic language detection and 52 translation languages
- 🖱️ Translate selected text by hovering over the lookup icon or pressing a shortcut
- 📸 Translate a screenshot or copy the recognized text straight to the clipboard
- 🔊 Listen to text with a choice of text-to-speech services
- 🌐 Choose from over 20 services, including system dictionaries, online translation, and local AI models

**If you like this app, please consider giving it a [Star](https://github.com/tisfeng/Easydict) ⭐️, thanks! (^-^)**

## Installation

Requires macOS 14 or later. Download [2.31.0](https://github.com/tisfeng/Easydict/releases/tag/2.31.0) for macOS 13 or [2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2) for macOS 11 and 12.

### Homebrew Installation (Recommended)

```bash
brew install --cask easydict
```

### Manual Installation

[Download](https://github.com/tisfeng/Easydict/releases) the latest release.

---

## Usage

| Action | How to use it | Preview |
| --- | --- | --- |
| Typed text | Press `⌥ + A`, type your text, then press Return. | ![Typed text](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.28.46-1674185354.gif) |
| Mouse selection | Select text and hover over the lookup icon. | ![Mouse selection](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.01.35-1674183779.gif) |
| Selection shortcut | Select text and press `⌥ + D`. | ![Selection shortcut](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.24.37-1674185125.gif) |
| Screenshot translation | Press `⌥ + S` and select an area to translate. | ![Screenshot translation](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.26.25-1674185209.gif) |
| Silent OCR | Press `⌥ + ⇧ + S` and select an area to copy its text to the clipboard. | ![Silent OCR](https://github.com/Jerry23011/Easydict/assets/89069957/c16f3c20-1748-411e-be04-11d8fe0e61af) |

---

## Documentation

- 📖 [Complete Usage Guide](./docs/user-docs/en/GUIDE.md) - Detailed features, configuration and tips
- 💻 [Command Line Tool (CLI)](./docs/user-docs/en/CLI.md) - Terminal translation, polishing, OCR, TTS, favorites, and Anki
- 🌐 [Services Overview](./docs/user-docs/en/SERVICES.md) - Complete service list and access requirements
- 🍎 [How to use Apple Dictionary](./docs/user-docs/en/How-to-use-macOS-system-dictionary-in-Easydict.md)
- 📚 [How to use MDict](./docs/user-docs/en/How-to-use-MDict-in-Easydict.md)
- 🍎 [How to use Apple Translate](./docs/user-docs/en/How-to-use-macOS-system-translation-in-Easydict.md)

## Feedback and contributions

**External pull requests are temporarily by invitation only.** Before writing code, discuss your idea in an [issue](https://github.com/tisfeng/Easydict/issues) and wait for a maintainer’s invitation and confirmation from the bot. Link that issue in your PR. The bot closes uninvited PRs, including drafts. See the [contribution guide](./website/src/docs-content/en/contributing.md#pr-invitations).

Issues, discussion, and reviews remain open to everyone in any language. Our translation bot helps us understand each other.

Search [existing issues](https://github.com/tisfeng/Easydict/issues) first. For bugs, include steps to reproduce the problem and remove private information from logs before sharing them. For suggestions, describe your use case and the outcome you want.

If we use a suggestion you make on someone else’s issue or pull request, we can credit you as a co-author of the commit.

[Contributing and attribution](https://easydict.app/docs/contributing/) · [Build from source](https://easydict.app/docs/contributing/#build-the-app) · [Help translate Easydict](./docs/user-docs/en/How-to-translate-Easydict.md)

---

## Acknowledgements

- This project was inspired by [saladict](https://github.com/crimx/ext-saladict) and [Bob](https://github.com/ripperhe/Bob), and the initial version was made based on [Bob (GPL-3.0)](https://github.com/1xiaocainiao/Bob). Easydict has made many improvements and optimizations on the original project, and many features and UI are referenced from Bob.
- Screenshot feature is based on [isee15](https://github.com/isee15)'s [Capture-Screen-For-Multi-Screens-On-Mac](https://github.com/isee15/Capture-Screen-For-Multi-Screens-On-Mac), and optimized on this project.
- Select text feature is referenced from [PopClip](https://pilotmoon.com/popclip/).

## Statement

Easydict is licensed under the [GPL-3.0](https://github.com/tisfeng/Easydict/blob/main/LICENSE) open source license, which is for learning and communication only. Anyone can get this product and source code for free. If you believe that your legal rights have been violated, please contact the [author](https://github.com/tisfeng) immediately. You can use the source code freely, but you must attach the corresponding license and copyright.

## Sponsor

Easydict is a free and open source project. If you like this project and find it helpful, you can consider sponsoring this project to support it, so that it can go further.

Thanks to [@CanglongCl](https://github.com/CanglongCl) for providing the Apple Developer account, which solved the app [signature issue](https://github.com/tisfeng/Easydict/issues/2), allowing more people to use Easydict conveniently.

<div>
  <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/IMG_4739-1684680971.JPG" width="30%">
</div>

Thanks to all sponsors for their generous support. For details, please see the [Sponsor List](./docs/user-docs/en/SPONSOR_LIST.md).

---

## Star History

<a href="https://www.star-history.com/?repos=tisfeng%2Feasydict&amp;type=date&amp;legend=top-left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=tisfeng%2Feasydict&amp;type=Date&amp;theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=tisfeng%2Feasydict&amp;type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=tisfeng%2Feasydict&amp;type=Date" />
  </picture>
</a>
