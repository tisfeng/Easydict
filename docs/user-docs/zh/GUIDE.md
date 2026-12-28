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
- **朗读（TTS）**：支持 Apple、百度、Bing、Google 和有道，可在 TTS 设置中切换默认语音与自动朗读。

静默截图 OCR 使用全局默认源语言。在翻译窗口的语言栏切换源语言时，全局默认值也会随之改变。如果 OCR 漏识别了文字，请在翻译窗口的语言栏将源语言切回“自动检测”，再截取同一区域。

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

在 **Easydict → 设置 → 通用 → 应用集成** 中打开「启用命令行工具」。无需开启 HTTP 服务器。
macOS 可能会要求管理员授权。关闭开关只会移除终端中的命令入口，不会卸载 Easydict。
只要应用位置和链接目标不变，更新后仍可直接使用。

打开终端，试试以下命令。识别图片时，请把 `example.png` 换成自己的图片路径。

```sh
edict --version
edict translate 'Hello, world!' --to zh-Hans
edict t "hello" -s deepl -s google
edict t -i article.txt --to zh-Hans --format json -o result.json
edict polish "This sentence need better grammar."
edict ocr example.png --translate --to zh-Hans
edict speak "Hello, world!"
edict services --enabled
edict query "hello"
```

开关会在 `/usr/local/bin/easydict` 和短命令 `/usr/local/bin/edict` 创建指向内置工具的软链接（两者等价）。`translate` 在终端输出译文，`query` 打开查词窗口。运行 `edict --help` 或 `edict help <子命令>` 查看全部参数，完整子命令与选项说明见 [命令行工具参考](./CLI.md)。
如果终端提示 `command not found`，请检查开关是否已打开，且 `PATH` 包含 `/usr/local/bin`。

如果你更喜欢手动配置，且 Easydict 位于「应用程序」文件夹、当前用户可写入 `/usr/local/bin`，也可以在终端执行以下命令。如果路径已被占用，命令会保留原有文件。

```sh
cli="/Applications/Easydict.app/Contents/MacOS/easydict-cli"
for name in easydict edict; do
  link="/usr/local/bin/$name"
  [ -x "$cli" ] && [ ! -e "$link" ] && [ ! -L "$link" ] && ln -sh "$cli" "$link"
done
```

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
