---
title: "命令行工具（CLI）"
---

Easydict 内置原生命令行工具 `easydict`（同时提供简短命令别名 **`edict`**），无需开启 HTTP 服务器即可通过本地 Unix Socket 直接调用 Easydict 的翻译、润色、OCR、朗读、取词、查词窗口、历史收藏与 Anki 制卡等能力，适合终端查词、Shell 管道、文件批处理、Raycast / Alfred 与自动化脚本。

## 启用与安装

在 **Easydict → 设置 → 通用 → 应用集成** 中打开「启用命令行工具」。macOS 可能会提示管理员授权，以在 `/usr/local/bin/easydict` 和 `/usr/local/bin/edict` 创建软链接（若 `/usr/local/bin/edict` 已被其他程序占用，会自动保留原文件并仅安装 `easydict`）。关闭开关会移除命令入口，不会卸载 Easydict。

也可以手动创建软链接（假设 Easydict 位于「应用程序」目录）：

```sh
cli="/Applications/Easydict.app/Contents/MacOS/easydict-cli"
for name in easydict edict; do
  link="/usr/local/bin/$name"
  [ -x "$cli" ] && [ ! -e "$link" ] && [ ! -L "$link" ] && ln -sh "$cli" "$link"
done
```

如果终端提示 `command not found`，请确认开关已开启且 `PATH` 包含 `/usr/local/bin`。

## 全局参数

以下参数可用于所有子命令：

| 参数 | 说明 |
| --- | --- |
| `--no-launch` | Easydict 未运行时不自动后台拉起 |
| `--bundle-id <id>` | 指定目标 Easydict 的 Bundle ID（默认自动匹配所属应用） |
| `--socket <path>` | 手动指定 Unix Domain Socket 路径 |
| `--version` | 查看版本信息 |
| `-h, --help` | 查看帮助信息（子命令可用 `easydict help <subcommand>` 或 `easydict <subcommand> -h`） |

## 常用文本输入源与输出控制

`translate`、`polish`、`detect`、`speak`、`query`、`anki add` 均支持多种文本输入方式（每次指定一种）：

- 位置参数：`edict translate "Hello, world!"`
- 文本文件（UTF-8）：`-i, --input <path>`
- 标准输入（管道或 `-`）：`echo "Bonjour" | edict translate --to en`
- 剪贴板：`--clipboard`
- 前台应用选中文本：`--selected`

输出格式与文件保存：

- `--format <text|json|jsonl>`：指定输出格式（默认 `text`，保留 `--json` / `--jsonl` 简写）
- `-o, --output <path>`：将纯文本、流式内容或 JSON 结果保存到指定文件（`translate`/`polish` 默认流式实时写入）

## 子命令参考

### `translate`（别名 `t`）— 静默翻译

在终端直接输出译文，支持单服务流式输出或多服务并发对比。

| 参数 | 说明 |
| --- | --- |
| `-s, --service <id\|name>` | 指定服务 ID（大小写不敏感，如 `deepl`、`openai`、`google`、`apple`、`Type#UUID`）或自定义显示名；可重复传入实现多服务对比 |
| `--all` | 使用目标窗口中所有已启用的服务并发翻译（不可与 `-s` 同用） |
| `--window <fixed\|mini\|main>` | 指定 `--all` 或默认服务解析所使用的窗口配置（默认 `fixed`） |
| `-f, --from <code\|auto>` | 源语言 BCP-47 代码（默认 `auto`） |
| `-t, --to <code>` | 目标语言 BCP-47 代码（省略时按应用语言偏好自动推断） |
| `--stream` / `--no-stream` | 单服务流式输出开关（默认开启） |
| `--type <auto\|translate\|dictionary\|sentence>` | 查询模式（默认 `auto`） |
| `--dict <name>` | 指定要查询的 Apple 系统词典名称（可重复） |
| `-i, --input <path>` | 从 UTF-8 文本文件读取输入 |
| `--clipboard` / `--selected` | 从剪贴板或当前选中文本读取输入 |
| `-o, --output <path>` | 将译文或 JSON 结果保存到指定文件 |
| `--format <text\|json\|jsonl>` | 输出格式（默认 `text`，等价简写 `--json` / `--jsonl`） |
| `--copy` | 将译文同步复制到剪贴板 |
| `--record` | 将本次翻译记入生词本。请先在“设置 → 通用 → 应用集成”中开启“生词本” |
| `--favorite` / `--fav` | 将本次翻译直接保存到应用内收藏（单服务模式） |
| `--anki` | 单服务翻译后通过 AnkiConnect 添加卡片到 Anki |

生词本默认关闭。关闭时，即使传入 `--record` 也不会写入文件。正式版默认将记录追加到
`~/Library/Application Support/com.izual.Easydict/Vocabulary/words.jsonl`。如果在“应用集成”中另选了目录，记录会写入该目录下的 `words.jsonl`。

```sh
edict translate "Hello, world!" --to zh-Hans
edict t "hello" -s deepl -s google
edict t -i article.txt --to zh-Hans -o article_zh.txt
edict t -i article.txt -s deepl --format json -o result.json
edict t "hello" --all --window mini
edict t --clipboard --copy
```

### `polish`（别名 `p`）— 静默文本润色

默认调用内置 `Polishing` 服务润色文本，也可用 `-s` 指定其他 AI 服务。支持 `-i/--input`、`--clipboard`、`--selected`、`-f/--from`、`-o/--output`、`--format <text|json|jsonl>`、`--stream`/`--no-stream`、`--copy`、`--json`、`--jsonl`。

```sh
edict polish "This sentence need better grammar."
edict p -i draft.md -o polished.md
```

### `summary`（别名 `sum`）与 `explain`（别名 `exp`）— AI 总结与解释

分别调用内置 `Summary` 与 `Explain` 服务，支持与 `polish` 相同的流式、文件输入输出、剪贴板与格式参数。

```sh
edict summary -i article.md -o summary.md
edict explain "spill the tea"
```

### `ocr` — 图片与截图文字识别

支持本地图片、stdin 字节流、`--clipboard` 或 `--screenshot`，支持 `-f/--from`、`--engine <id|name>`、`--translate`（配合 `-t/--to`、`-s/--service`）、`-o/--output`、`--format <text|json>`、`--copy`、`--json`。

```sh
edict ocr example.png
edict ocr --clipboard --copy
edict ocr --screenshot --translate --to zh-Hans -s deepl -o translated.txt
edict ocr formula.png --engine openai --format json -o formula.json
```

### `detect` — 语言检测

检测文本语言并返回 BCP-47 代码。支持 `-i/--input`、`--clipboard`、`--selected`、`-o/--output`、`--format <text|json>`、`--json`。

```sh
edict detect "Bonjour tout le monde"
```

### `selected-text` — 获取当前选中文本

读取前台应用当前选中的文本（需授予辅助功能权限）。支持 `-o/--output`、`--format <text|json>`、`--json`。

### `speak`（别名 `tts`）— 语音朗读

调用 Easydict 的朗读引擎播放语音，支持 `-i/--input`、`-l/--lang`、`-s/--service`（`mili-tts`/`apple`/`youdao`/`google`/`bing`/`baidu`）、`--accent`、`--clipboard`、`--selected`、`--no-wait`、`--json`。

不指定服务时，沿用应用里的英语单词、默认和备用朗读设置。用 `-s mili-tts` 指定米粒 TTS 时，语言识别与合成都在本机完成，英式英语及其他不支持的语言交给 Apple 朗读。`--voice` 和 `--rate` 只影响本次朗读，省略时沿用应用设置。

所有服务都支持 `--rate`（0.6–1.6）。`--voice` 仅配合 `-s mili-tts` 使用，可选 `suqing`（苏晴）、`linxi`（林溪）、`luchuan`（陆川）。用 `services --tts` 查看朗读服务。

```sh
edict speak "Hello, world!"
edict speak "你好，Easydict" -s mili-tts --voice suqing --rate 0.8
edict tts "Good morning." -s mili-tts -l en --accent us --voice linxi
edict services --tts
edict speak "ephemeral" -l en -s youdao --accent us
```

### `query`（别名 `q`）— 打开查词窗口

唤起 Easydict 查词窗口并填入文本或图片，支持 `-i/--input`、`--image <path>`、`-f/--from`、`-t/--to`、`--window <fixed|mini|main>`、`--clipboard`、`--selected`、`--no-auto-query`、`--json`。

```sh
edict query "hello"
edict q "bonjour" --from fr --to en --window mini
```

### `action` — 触发全局快捷动作

支持 `input-translate`、`snip-translate`、`select-translate`、`pasteboard-translate`、`silent-screenshot-ocr`、`screenshot-ocr`、`pasteboard-ocr`、`show-mini-window`、`show-ocr-window`、`polish-and-replace`、`translate-and-replace`、`toggle-auto-select-text`。

### `services` — 查看可用服务

列出所有或已启用的服务 ID、启停状态、流式状态、显示名称及 `[ocr,tts]` 能力标记，支持 `--enabled`、`--window <fixed|mini|main>`、`--ocr`、`--tts`、`-o/--output`、`--format <text|json>`、`--json`。

### `languages`（别名 `lang`）— 查看支持的语言代码

列出全部支持的 BCP-47 语言代码与名称，支持 `-s/--search`、`-o/--output`、`--format <text|json>`、`--json`。

### `history` 与 `favorites`（别名 `fav`）

- `edict history [list] [-s/--search <keyword>] [-l/--limit <n>] [--format <text|json>] [-o/--output <path>]`
- `edict history export [--json] [-o/--output <path>]`（默认 CSV） / `edict history clear`
- `edict favorites [list|add|remove|export|clear]`

### `anki` — 发送词条到 Anki

支持 `-i/--input`、`--clipboard`、`--selected`、`-s/--service`、`-f/--from`、`-t/--to`、`-o/--output`、`--format <text|json>`、`--json`。

```sh
edict anki add "ephemeral" -s apple
```

### `status` — 查看应用与连接状态

支持 `-o/--output`、`--format <text|json>`、`--json`。

```sh
edict status --json
```
