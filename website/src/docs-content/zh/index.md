---
title: "Easydict 使用指南"
---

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

可在“设置 → 翻译 → 更多快捷键”和“设置 → 截图 → 更多快捷键”中修改全局快捷键，或为剪贴板翻译、翻译并替换、润色并替换等操作设置快捷键。

## 系统权限

在“系统设置 → 隐私与安全性”中按需授权（重装或更换签名后可能需要重新授权）：

- **辅助功能**：划词取词与文本替换。
- **屏幕录制**：截图翻译与截图 OCR。
- **自动化**：配合浏览器或快捷指令时使用。

## 划词翻译

划词时默认不排除任何语言。要对某些语言隐藏查询图标，请在“设置 → 划词 → 图标触发条件 → 排除语言”中勾选一种或多种语言。选择“不排除任何语言”可清空列表。排除语言和最小字符长度只影响图标是否自动显示，不影响快捷键划词。

## 截图 OCR 与朗读

- **OCR**：默认由 Apple Vision 在本机识别文字和二维码。要提取可编辑的 LaTeX 公式，可在“设置 → 截图”选择已配置的识图服务，例如 OpenAI、Codex、Claude、Gemini、DeepSeek 或自定义 OpenAI。请选用支持图片输入的模型。远程服务会收到你的截图。

## 语音朗读

打开「设置 → 翻译 → 语音朗读」，点音色旁的喇叭就能试听，不用先切换默认服务。[听听苏晴朗读中英文](https://github.com/user-attachments/assets/8d2c8291-068b-4dca-8ed0-5a481feb6034)。

- **离线朗读**：默认使用米粒 TTS（mili-tts），支持普通话、美式英语和中英混读。在「离线 AI 语音」下的「米粒 TTS」一栏可试听苏晴（默认）、林溪或陆川。主模型约 5 MB，首次使用时加载，播完即释放。
- **主备服务**：可选米粒 TTS、Apple、有道、Bing、Google 或百度。比如用有道读中文长句，开播前失败时让苏晴来读。英式英语和其他不支持的语言会跳过米粒 TTS。使用在线服务时，朗读文本会发送给该服务。
- **英语单词**：可以单独选有道读单词，让苏晴读句子。也可以跟随默认服务，选择美音或英音，并设置查词后是否自动播放。所有渠道都能调整语速（0.6–1.6 倍）。

![有道作为默认服务，米粒 TTS作为备用服务](/demos/speech-settings.png)

## 配置服务

打开“设置 → 服务”可添加、启停、排序服务，并为主窗口、悬浮窗口和迷你窗口分别勾选服务。完整服务清单与访问条件见[服务总览](/zh/docs/services/)。

专题指南：[Apple Dictionary](/zh/docs/apple-dictionary/) · [MDict](/zh/docs/mdict/) · [Apple 翻译](/zh/docs/apple-translate/)

[命令行服务配置](/zh/docs/services/#cli)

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

## 进阶使用

### 命令行工具

在 **Easydict → 设置 → 通用 → 应用集成** 中打开「启用命令行工具」。
以下命令分别在终端输出译文、识别并翻译图片。请把 `example.png` 换成你的图片路径。

```sh
easydict translate hi --to zh-Hans
easydict ocr example.png --translate
```

如果短命令 `edict` 已被其他程序占用，请使用 `easydict`。更多示例见[命令行工具指南](/zh/docs/cli/)。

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
