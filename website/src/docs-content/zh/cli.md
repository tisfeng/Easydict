---
title: "命令行工具（CLI）"
---

Easydict 内置原生命令行工具 `easydict`，无需开启 HTTP 服务器即可通过本地 Unix Socket 直接调用 Easydict 的翻译、润色、OCR、朗读、取词、查词窗口、历史收藏与 Anki 制卡等能力，适合终端查词、Shell 管道、Raycast / Alfred 与自动化脚本。

## 启用与安装

在 **Easydict → 设置 → 通用 → 应用集成** 中打开「启用命令行工具」。macOS 可能会提示管理员授权以在 `/usr/local/bin/easydict` 创建软链接。关闭开关会移除命令入口，不会卸载 Easydict。

也可以手动创建软链接（假设 Easydict 位于「应用程序」目录）：

```sh
cli="/Applications/Easydict.app/Contents/MacOS/easydict-cli"
link="/usr/local/bin/easydict"
[ -x "$cli" ] && [ ! -e "$link" ] && [ ! -L "$link" ] && ln -sh "$cli" "$link"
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

## 常用文本输入源

`translate`、`polish`、`detect`、`speak`、`query`、`anki add` 均支持多种输入方式（每次指定一种）：

- 位置参数：`easydict translate "Hello, world!"`
- 标准输入（管道或 `-`）：`echo "Bonjour" | easydict translate --to en`
- 剪贴板：`--clipboard`
- 前台应用选中文本：`--selected`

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
| `--clipboard` / `--selected` | 从剪贴板或当前选中文本读取输入 |
| `--copy` | 将译文同步复制到剪贴板 |
| `--record` | 将本次翻译记入生词本 |
| `--anki` | 单服务翻译后通过 AnkiConnect 添加卡片到 Anki |
| `--json` / `--jsonl` | 输出结构化 JSON 或流式 NDJSON 事件 |

```sh
easydict translate "Hello, world!" --to zh-Hans
easydict t "hello" -s deepl
easydict t "hello" -s deepl -s google
easydict t "hello" --all --window mini
easydict t --clipboard --copy
easydict t "serendipity" -s apple --type dictionary --anki
```

### `polish`（别名 `p`）— 静默文本润色

默认调用内置 `Polishing` 服务润色文本，也可用 `-s` 指定其他 AI 服务。支持 `--clipboard`、`--selected`、`-f/--from`、`--stream`/`--no-stream`、`--copy`、`--json`、`--jsonl`。

```sh
easydict polish "This sentence need better grammar."
easydict p --clipboard --copy
```

### `ocr` — 图片与截图文字识别

支持本地图片、stdin 字节流、`--clipboard` 或 `--screenshot`，支持 `-f/--from`、`--engine <id|name>`、`--translate`（配合 `-t/--to`、`-s/--service`）、`--copy`、`--json`。

```sh
easydict ocr example.png
easydict ocr --clipboard --copy
easydict ocr --screenshot --translate --to zh-Hans -s deepl
easydict ocr formula.png --engine openai --json
```

### `detect` — 语言检测

检测文本语言并返回 BCP-47 代码。支持 `--clipboard`、`--selected`、`--json`。

```sh
easydict detect "Bonjour tout le monde"
```

### `selected-text` — 获取当前选中文本

读取前台应用当前选中的文本（需授予辅助功能权限）。支持 `--json`。

### `speak`（别名 `tts`）— 语音朗读

调用 Easydict 的朗读引擎播放语音，支持 `-l/--lang`、`-s/--service`（`apple`/`youdao`/`google`/`bing`/`baidu`）、`--accent`、`--clipboard`、`--selected`、`--no-wait`、`--json`。

```sh
easydict speak "Hello, world!"
easydict speak "ephemeral" -l en -s youdao --accent us
```

### `query`（别名 `q`）— 打开查词窗口

唤起 Easydict 查词窗口并填入文本或图片，支持 `--image <path>`、`-f/--from`、`-t/--to`、`--window <fixed|mini|main>`、`--clipboard`、`--selected`、`--no-auto-query`、`--json`。

```sh
easydict query "hello"
easydict q "bonjour" --from fr --to en --window mini
```

### `action` — 触发全局快捷动作

支持 `input-translate`、`snip-translate`、`select-translate`、`pasteboard-translate`、`silent-screenshot-ocr`、`screenshot-ocr`、`pasteboard-ocr`、`show-mini-window`、`show-ocr-window`、`polish-and-replace`、`translate-and-replace`、`toggle-auto-select-text`。

### `services` — 查看可用服务

列出所有或已启用的服务 ID、启停状态、是否流式与显示名称，支持 `--enabled`、`--window <fixed|mini|main>`、`--json`。

### `history` 与 `favorites`（别名 `fav`）

- `easydict history [list] [-s/--search <keyword>] [-l/--limit <n>] [--json]`
- `easydict history export [--json]`（默认 CSV） / `easydict history clear`
- `easydict favorites [list|add|remove|export|clear]`

### `anki` — 发送词条到 Anki

```sh
easydict anki add "ephemeral" -s apple
```

### `status` — 查看应用与连接状态

```sh
easydict status --json
```
