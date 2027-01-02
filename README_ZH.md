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
<a href="./README_ZH.md">中文</a> &nbsp;&nbsp;|&nbsp;&nbsp; <a href="./README.md">English</a> &nbsp;&nbsp;|&nbsp;&nbsp; <a href="https://easydict.app/zh/">官网</a>
</div>

## Easydict

Easydict 是一款简洁优雅、免费开源的 macOS 词典与翻译应用，让查词和翻译变得轻松自然。

开箱即用，自动识别输入语言，支持输入翻译、划词翻译和 OCR 截图翻译。你可以在同一个窗口里对比词典释义、不同服务的译文和 AI 的详细解释。

Easydict 支持 **20 多种词典与翻译服务**，包括 Apple 系统词典、MDict、有道词典、Apple 翻译、DeepL、Google、Bing，以及 OpenAI、Gemini、Claude、DeepSeek 等 AI 服务。你还可以通过 Ollama 使用本地模型，或接入 Codex、Claude Code 等命令行工具。

[查看全部服务](./docs/user-docs/zh/SERVICES.md) · [使用指南](./docs/user-docs/zh/GUIDE.md) · [官方网站](https://easydict.app/zh/)

![Log](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/Log-1688378715.png)

> [!NOTE]
> **🙋 欢迎参与 Easydict 项目维护**
>
> 随着 Easydict 的用户越来越多，我们也收到了越来越多的 Issue 和 PR。欢迎大家一起跟进用户反馈、复现问题、讨论功能需求、审查 PR 和验证改动。
>
> 参与维护不一定需要会写代码。无论你是开发者、产品经理、UI/UX 设计师，还是热心用户，都欢迎参与。
>
> [了解如何参与项目维护](https://github.com/tisfeng/Easydict/issues/1475)

<table>
    <td> <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-05-28_16.32.18-1685262784.png">
    <td> <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-05-28_16.32.26-1685262803.png">
</table>

## 功能特性

- 🚀 开箱即用，自动识别输入语言，支持 52 种可选翻译语言
- 🖱️ 选中文字后，悬停在查询图标上或按快捷键即可翻译
- 📸 截图翻译，或用静默 OCR 将文字直接复制到剪贴板
- 🔊 [语音朗读](./docs/user-docs/zh/GUIDE.md#语音朗读)：内置米粒 TTS（mili-tts），支持离线朗读普通话、美式英语和中英混合文本
- 🌐 支持 20 多种服务，包括系统词典、在线翻译和本地 AI 模型

**如果觉得这个应用还不错，给个 [Star](https://github.com/tisfeng/Easydict) ⭐️ 支持一下吧 (^-^)**

## 安装

支持 macOS 14 及以上版本。macOS 13 用户请下载 [2.31.0](https://github.com/tisfeng/Easydict/releases/tag/2.31.0)，macOS 11 和 12 用户请下载 [2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2)。

### Homebrew 安装（推荐）

```bash
brew install --cask easydict
```

### 手动下载安装

[下载](https://github.com/tisfeng/Easydict/releases) 最新版本的 Easydict。

---

## 使用方式

| 使用方式 | 操作 | 预览 |
| --- | --- | --- |
| 输入翻译 | 按 `⌥ + A`，输入文字后按回车 | ![输入翻译](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.28.46-1674185354.gif) |
| 鼠标划词 | 选中文字，将鼠标悬停在查询图标上 | ![鼠标划词](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.01.35-1674183779.gif) |
| 快捷键划词 | 选中文字后按 `⌥ + D` | ![快捷键划词](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.24.37-1674185125.gif) |
| 截图翻译 | 按 `⌥ + S`，框选要翻译的区域 | ![截图翻译](https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/iShot_2023-01-20_11.26.25-1674185209.gif) |
| 静默截图 OCR | 按 `⌥ + ⇧ + S`，框选区域后文字会自动复制到剪贴板 | ![静默截图 OCR](https://github.com/Jerry23011/Easydict/assets/89069957/c16f3c20-1748-411e-be04-11d8fe0e61af) |

---

## 文档

- 📖 [完整使用指南](./docs/user-docs/zh/GUIDE.md) - 详细功能说明和配置方法
- 💻 [命令行工具（CLI）](./docs/user-docs/zh/CLI.md) - 终端翻译、润色、OCR、朗读、收藏与 Anki 集成
- 🌐 [服务总览](./docs/user-docs/zh/SERVICES.md) - 完整服务清单和配置条件
- 🍎 [如何使用 macOS 系统词典](./docs/user-docs/zh/How-to-use-macOS-system-dictionary-in-Easydict.md)
- 📚 [如何使用 MDict](./docs/user-docs/zh/How-to-use-MDict-in-Easydict.md)
- 🍎 [如何使用 macOS 系统翻译](./docs/user-docs/zh/How-to-use-macOS-system-translation-in-Easydict.md)

## 问题反馈与参与贡献

**外部 PR 暂时实行邀请制。** 动手前请先在 [Issue](https://github.com/tisfeng/Easydict/issues) 里讨论，等维护者明确邀请并收到 Bot 确认后再开发，提交时关联该 Issue。Bot 会关闭未经邀请的 PR，包括草稿。详见[贡献指南](./CONTRIBUTING.md#pr-邀请制)。

欢迎所有人用熟悉的语言提交 Issue、参与讨论和审查。翻译 Bot 会协助沟通。

请先搜索[已有 Issue](https://github.com/tisfeng/Easydict/issues)。反馈问题时请附上复现步骤和运行日志，上传前请检查并移除隐私信息。提出建议时请描述使用场景和期望效果。

[贡献指南](./CONTRIBUTING.md) · [从源码构建](./docs/agents/build-and-test.md#从源码构建) · [参与本地化](./docs/user-docs/zh/How-to-translate-Easydict.md)

---

## 致谢

- 这个项目的灵感来自 [saladict](https://github.com/crimx/ext-saladict) 和 [Bob](https://github.com/ripperhe/Bob)，且初始版本是以 [Bob (GPL-3.0)](https://github.com/1xiaocainiao/Bob) 为基础开发。Easydict 在原项目上进行了许多改进和优化，很多功能和 UI 都参考了 Bob。
- 截图功能是基于 [isee15](https://github.com/isee15) 的 [Capture-Screen-For-Multi-Screens-On-Mac](https://github.com/isee15/Capture-Screen-For-Multi-Screens-On-Mac)，并在此基础上进行了优化。
- 鼠标划词功能参考了 [PopClip](https://pilotmoon.com/popclip/)。

## 声明

Easydict 为 [GPL-3.0](https://github.com/tisfeng/Easydict/blob/main/LICENSE) 开源协议，仅供学习交流，任何人都可以免费获取该产品和源代码。如果你认为您的合法权益受到侵犯，请立即联系[作者](https://github.com/tisfeng)。你可以自由使用源代码，但必须附上相应的许可证和版权声明。

## 赞助支持

Easydict 是一个免费开源的非营利项目。如果你喜欢这个项目，觉得它对你有帮助，可以考虑赞助支持一下这个项目，让它能够走得更远。

感谢 [@CanglongCl](https://github.com/CanglongCl) 提供的苹果开发者账号，解决了应用 [签名问题](https://github.com/tisfeng/Easydict/issues/2)，让更多人能够方便地使用 Easydict。

<div>
  <img src="https://raw.githubusercontent.com/tisfeng/ImageBed/main/uPic/IMG_4739-1684680971.JPG" width="30%">
</div>

感谢所有支持者的赞助，详情请查看 [赞助列表](./docs/user-docs/zh/SPONSOR_LIST.md)。

---

## Star History

<a href="https://www.star-history.com/?repos=tisfeng%2Feasydict&amp;type=date&amp;legend=top-left">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/svg?repos=tisfeng%2Feasydict&amp;type=Date&amp;theme=dark" />
    <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/svg?repos=tisfeng%2Feasydict&amp;type=Date" />
    <img alt="Star History Chart" src="https://api.star-history.com/svg?repos=tisfeng%2Feasydict&amp;type=Date" />
  </picture>
</a>
