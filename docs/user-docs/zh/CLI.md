# 命令行工具（CLI）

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

`translate`、`polish`、`summary`、`explain`、`detect`、`speak`、`query`、`anki add` 均支持多种文本输入方式（每次指定一种）：

- 位置参数：`edict translate "Hello, world!"`
- 文本文件（UTF-8）：`-i, --input <path>`（如 `edict t -i article.txt --to zh-Hans`）
- 标准输入（管道或 `-`）：`echo "Bonjour" | edict translate --to en`
- 剪贴板：`--clipboard`
- 前台应用选中文本：`--selected`

`translate`、`polish`、`summary`、`explain`、`ocr`、`detect`、`selected-text`、`services`、`languages`、`history list`、`favorites list`、`anki add` 和 `status` 支持以下输出选项。

- `--format <text|json|jsonl>` 默认输出纯文本。翻译、润色、摘要和解释支持 `jsonl`。也可以用 `--json` 或 `--jsonl` 指定格式。
- `-o, --output <path>` 将结果写入文件。流式输出从收到第一段内容时开始写入，中途失败可能留下部分内容。使用 `--no-stream` 或 `--format json` 可在完成后一次性写入。

---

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

生词本默认关闭。未开启时，`--record` 不会保存记录。正式版的默认文件为
`~/Library/Application Support/com.izual.Easydict/Vocabulary/words.jsonl`。如果在“应用集成”中另选了目录，记录会写入该目录下的 `words.jsonl`。

多服务翻译会保留每个服务的结果或错误。至少一个服务成功时退出码为 `0`，全部失败或 `--all` 对应窗口未启用任何服务时返回非零退出码。使用 `--anki` 时，制卡失败会保留译文并返回非零退出码。

示例：

```sh
edict translate "Hello, world!" --to zh-Hans
edict t "hello" -s deepl
edict t "hello" -s deepl -s google
edict t -i article.txt --to zh-Hans -o article_zh.txt
edict t -i article.txt -s deepl --to zh-Hans --format json -o result.json
edict t "hello" --all --window mini --format json -o compare.json
edict t --clipboard --copy
edict t "serendipity" -s apple --type dictionary --anki
echo "Bonjour" | edict t -f fr -t en --json
```

### `polish`（别名 `p`）— 静默文本润色

默认调用内置 `Polishing` 服务润色文本，也可用 `-s` 指定其他 AI 服务。

| 参数 | 说明 |
| --- | --- |
| `-s, --service <id\|name>` | 指定润色服务或支持聊天提示词的 AI 服务（默认 `Polishing`） |
| `-f, --from <code\|auto>` | 源语言代码（默认自动检测） |
| `-i, --input <path>` | 从 UTF-8 文本文件读取输入 |
| `--clipboard` / `--selected` | 从剪贴板或选中文本读取输入 |
| `-o, --output <path>` | 将润色结果写入指定文件（默认 `--stream` 实时流式写入） |
| `--format <text\|json\|jsonl>` | 输出格式（默认 `text`，等价简写 `--json` / `--jsonl`） |
| `--stream` / `--no-stream` | 流式输出开关（默认开启） |
| `--copy` | 将润色结果复制到剪贴板 |

示例：

```sh
edict polish "This sentence need better grammar."
edict p --clipboard --copy
```

### `summary`（别名 `sum`）与 `explain`（别名 `exp`）— AI 总结与解释

分别调用内置 `Summary` 与 `Explain` 服务（也支持 `-s` 指定支持聊天提示词的 AI 服务），参数与 `polish` 一致：支持 `-i/--input`、`--clipboard`、`--selected`、`-f/--from`、`-o/--output`（默认流式写入）、`--format <text|json|jsonl>`、`--stream`/`--no-stream`、`--copy`。

```sh
edict summary -i article.md -o summary.md
edict explain "spill the tea"
cat error.log | edict exp --copy
```

### `ocr` — 图片与截图文字识别

支持本地图片、stdin 字节流、剪贴板图片或交互式框选截图，并支持一键翻译与切换 OCR 引擎。

| 参数 | 说明 |
| --- | --- |
| `<imagePath>` | 图片路径，或传 `-` 从 stdin 读取图片字节 |
| `--clipboard` | 识别当前剪贴板中的图片 |
| `--screenshot` | 启动交互式框选截图并识别文字 |
| `-f, --from <code\|auto>` | 源语言代码（默认 `auto`） |
| `--engine <id\|name>` | 指定 OCR 引擎（如 `apple`、`openai` 等，默认遵循应用内 OCR 设置） |
| `--translate` | 识别完成后立即翻译 |
| `-t, --to <code>` | 配合 `--translate` 指定目标语言 |
| `-s, --service <id\|name>` | 配合 `--translate` 指定翻译服务 |
| `--copy` | 将识别（或翻译）结果复制到剪贴板 |
| `-o, --output <path>` | 将识别/翻译文本或 JSON 保存到指定文件 |
| `--format <text\|json>` | 输出格式（默认 `text`，简写 `--json`） |

示例：

```sh
easydict ocr example.png
easydict ocr --clipboard --copy
easydict ocr --screenshot --translate --to zh-Hans -s deepl
easydict ocr formula.png --engine openai --json
```

### `detect` — 语言检测

检测文本语言并返回 BCP-47 语言代码。支持 `--clipboard`、`--selected`、`--json`。

```sh
easydict detect "Bonjour tout le monde"
easydict detect --clipboard --json
```

### `selected-text` — 获取当前选中文本

读取前台应用当前选中的文本（需授予辅助功能权限）。支持 `--json`。

```sh
easydict selected-text
```

### `speak`（别名 `tts`）— 语音朗读

调用 Easydict 的朗读引擎播放语音，支持按 `Ctrl+C` 中断播放。

不指定服务时，沿用应用里的英语单词、默认和备用朗读设置。用 `-s mili-tts` 指定米粒 TTS 时，语言识别与合成都在本机完成，英式英语及其他不支持的语言交给 Apple 朗读。`--voice` 和 `--rate` 只影响本次朗读，省略时沿用应用设置。

| 参数 | 说明 |
| --- | --- |
| `-l, --lang <code>` | 朗读语言代码（默认自动检测） |
| `-s, --service <id\|name>` | 指定朗读服务（如 `mili-tts`、`apple`、`youdao`、`google`、`bing`、`baidu`） |
| `--rate <倍速>` | 所有服务均支持 0.6–1.6 倍速 |
| `--voice <音色>` | 仅配合 `-s mili-tts` 使用，支持 `suqing`（苏晴）、`linxi`（林溪）、`luchuan`（陆川） |
| `--accent <accent>` | 可选口音（如 `us`、`uk`） |
| `-i, --input <path>` | 从 UTF-8 文本文件读取 |
| `--clipboard` / `--selected` | 从剪贴板或选中文本读取 |
| `--no-wait` | 开始播放后立即返回，不等待播放结束 |
| `--json` | 输出 JSON |

示例：

```sh
easydict speak "Hello, world!"
edict speak "你好，Easydict" -s mili-tts --voice suqing --rate 0.8
edict tts "Good morning." -s mili-tts -l en --accent us --voice linxi
edict services --tts
easydict speak "ephemeral" -l en -s youdao --accent us
easydict tts --clipboard --no-wait
```

### `query`（别名 `q`）— 打开查词窗口

唤起 Easydict 查词窗口并填入文本或图片。

| 参数 | 说明 |
| --- | --- |
| `--image <path>` | 打开并 OCR 指定图片 |
| `-f, --from <code\|auto>` | 设置窗口源语言 |
| `-t, --to <code\|auto>` | 设置窗口目标语言 |
| `--window <fixed\|mini\|main>` | 指定目标窗口（悬浮窗、迷你窗、主窗口） |
| `-i, --input <path>` | 从 UTF-8 文本文件读取 |
| `--clipboard` / `--selected` | 从剪贴板或选中文本读取 |
| `--no-auto-query` | 仅填入文本，不自动发起查询 |
| `--json` | 输出 JSON |

示例：

```sh
easydict query "hello"
easydict q "bonjour" --from fr --to en --window mini
easydict q --image screenshot.png
```

### `action` — 触发全局快捷动作

触发 Easydict 已有的全局快捷键动作（支持 `--json`）：

- `input-translate`、`snip-translate`、`select-translate`、`pasteboard-translate`
- `silent-screenshot-ocr`、`screenshot-ocr`、`pasteboard-ocr`
- `show-mini-window`、`show-ocr-window`
- `polish-and-replace`、`translate-and-replace`、`toggle-auto-select-text`

```sh
easydict action snip-translate
easydict action silent-screenshot-ocr
```

### `services` — 查看可用服务

列出所有或已启用的服务 ID、启停状态、是否流式与显示名称。

| 参数 | 说明 |
| --- | --- |
| `--enabled` | 仅显示目标窗口已启用的服务 |
| `--window <fixed\|mini\|main>` | 指定要查看的窗口（默认 `fixed`） |
| `--ocr` / `--tts` | 仅显示支持 OCR（`ocr --engine`）或 TTS（`speak -s`）的服务 |
| `-o, --output <path>` | 将列表或 JSON 保存到指定文件 |
| `--format <text\|json>` | 输出格式（默认 `text`，简写 `--json`） |

```sh
edict services --enabled
edict services --ocr
edict services --tts
edict services --enabled --window mini --json
```

### `languages`（别名 `lang`）— 查看支持的语言代码

列出 Easydict 支持的全部 BCP-47 语言代码与名称，支持 `-s/--search <keyword>`、`-o/--output`、`--format <text|json>`、`--json`。

```sh
edict languages
edict lang --search chinese
```

### `history` — 查询历史记录

查看、搜索、导出或清空查询历史。

- `edict history [list] [-s/--search <keyword>] [-l/--limit <n>] [--format <text|json>] [--json] [-o/--output <path>]`
- `edict history export [-s/--search <keyword>] [-l/--limit <n>] [--json] [-o/--output <path>]`（默认导出 CSV）
- `edict history clear [--json]`

### `favorites`（别名 `fav`）— 收藏管理

管理已收藏的词条与译文。

- `edict favorites [list] [-s/--search <keyword>] [-l/--limit <n>] [--format <text|json>] [--json] [-o/--output <path>]`
- `edict favorites add <text> [-f/--from <code>] [-t/--to <code>] [--translation <text>] [--json]`
- `edict favorites remove [<text>] [--id <uuid>] [--json]`
- `edict favorites export [-s/--search <keyword>] [-l/--limit <n>] [--json] [-o/--output <path>]`（默认导出 CSV）
- `edict favorites clear [--json]`

### `anki` — 发送词条到 Anki

复用应用内 AnkiConnect 配置与字段映射，将查词结果写入 Anki。支持 `-i/--input`、`--clipboard`、`--selected`、`-s/--service`、`-f/--from`、`-t/--to`、`-o/--output`、`--format <text|json>`、`--json`。

```sh
edict anki add "ephemeral"
edict anki add "ephemeral" -s apple --format json -o anki.json
edict anki add --clipboard
```

### `status` — 查看应用与连接状态

显示当前连接的 Easydict Bundle ID、版本号、Socket 路径以及 HTTP 服务器状态。支持 `-o/--output`、`--format <text|json>`、`--json`。

```sh
easydict status --json
```
