---
title: "Command Line Tool (CLI)"
---

Easydict ships with a native `easydict` command-line interface that talks directly to the running app over a local Unix domain socket (no HTTP server required). It exposes translation, text polishing, OCR, text-to-speech, selected-text reading, query windows, history/favorites, and AnkiConnect export for terminal workflows, shell pipelines, Raycast/Alfred, and scripts.

## Setup

In **Easydict → Settings → General → Integrations**, turn on **Enable command line tool**. macOS may ask for administrator authorization to create a symbolic link at `/usr/local/bin/easydict`. Turning the switch off removes the command entry without uninstalling Easydict.

For manual setup (assuming Easydict is in `/Applications`):

```sh
cli="/Applications/Easydict.app/Contents/MacOS/easydict-cli"
link="/usr/local/bin/easydict"
[ -x "$cli" ] && [ ! -e "$link" ] && [ ! -L "$link" ] && ln -sh "$cli" "$link"
```

If Terminal reports `command not found`, check that the switch is enabled and `/usr/local/bin` is in your `PATH`.

## Global options

Available on every subcommand:

| Option | Description |
| --- | --- |
| `--no-launch` | Do not automatically launch Easydict if it is not running |
| `--bundle-id <id>` | Target a specific Easydict bundle identifier (defaults to the enclosing app) |
| `--socket <path>` | Override the Unix domain socket path |
| `--version` | Show the version |
| `-h, --help` | Show help (`easydict help <subcommand>` or `easydict <subcommand> -h` for details) |

## Common text input sources

`translate`, `polish`, `detect`, `speak`, `query`, and `anki add` all accept one of:

- Positional arguments: `easydict translate "Hello, world!"`
- Standard input (pipe or `-`): `echo "Bonjour" | easydict translate --to en`
- Clipboard: `--clipboard`
- Selected text in the frontmost app: `--selected`

## Subcommands

### `translate` (alias `t`) — Silent translation

Prints translations directly to stdout, with incremental streaming for single-service queries and concurrent comparison across multiple services.

| Option | Description |
| --- | --- |
| `-s, --service <id\|name>` | Service ID (case-insensitive, e.g. `deepl`, `openai`, `google`, `apple`, `Type#UUID`) or custom display name; repeat to compare multiple services |
| `--all` | Translate concurrently with all enabled services in the target window (cannot be combined with `-s`) |
| `--window <fixed\|mini\|main>` | Window profile used by `--all` or default service resolution (default: `fixed`) |
| `-f, --from <code\|auto>` | Source language BCP-47 code (default: `auto`) |
| `-t, --to <code>` | Target language BCP-47 code (auto-inferred when omitted) |
| `--stream` / `--no-stream` | Stream output incrementally for single-service streaming queries (default: on) |
| `--type <auto\|translate\|dictionary\|sentence>` | Query mode (default: `auto`) |
| `--dict <name>` | Apple Dictionary name to query (repeatable) |
| `--clipboard` / `--selected` | Read input from clipboard or current selection |
| `--copy` | Copy the translated output to the macOS clipboard |
| `--record` | Record the translation into the vocabulary notebook |
| `--anki` | Add the translation result to Anki via AnkiConnect (single-service mode) |
| `--json` / `--jsonl` | Output structured JSON or streaming NDJSON events |

```sh
easydict translate "Hello, world!" --to zh-Hans
easydict t "hello" -s deepl
easydict t "hello" -s deepl -s google
easydict t "hello" --all --window mini
easydict t --clipboard --copy
easydict t "serendipity" -s apple --type dictionary --anki
```

### `polish` (alias `p`) — Silent text polishing

Polishes text using the built-in `Polishing` service by default, or another AI service via `-s`. Supports `--clipboard`, `--selected`, `-f/--from`, `--stream`/`--no-stream`, `--copy`, `--json`, and `--jsonl`.

```sh
easydict polish "This sentence need better grammar."
easydict p --clipboard --copy
```

### `ocr` — Image and screenshot OCR

Recognizes text from a file, stdin, `--clipboard`, or `--screenshot`. Supports `-f/--from`, `--engine <id|name>`, `--translate` (with `-t/--to`, `-s/--service`), `--copy`, and `--json`.

```sh
easydict ocr example.png
easydict ocr --clipboard --copy
easydict ocr --screenshot --translate --to zh-Hans -s deepl
easydict ocr formula.png --engine openai --json
```

### `detect` — Language detection

Detects the language of input text and returns its BCP-47 code. Supports `--clipboard`, `--selected`, and `--json`.

```sh
easydict detect "Bonjour tout le monde"
```

### `selected-text` — Read selected text

Reads the currently selected text from the frontmost application (requires Accessibility permission). Supports `--json`.

### `speak` (alias `tts`) — Text-to-speech

Speaks text aloud using Easydict's TTS configuration. Supports `-l/--lang`, `-s/--service` (`apple`/`youdao`/`google`/`bing`/`baidu`), `--accent`, `--clipboard`, `--selected`, `--no-wait`, and `--json`.

```sh
easydict speak "Hello, world!"
easydict speak "ephemeral" -l en -s youdao --accent us
```

### `query` (alias `q`) — Open a query window

Opens an Easydict window pre-filled with text or an image. Supports `--image <path>`, `-f/--from`, `-t/--to`, `--window <fixed|mini|main>`, `--clipboard`, `--selected`, `--no-auto-query`, and `--json`.

```sh
easydict query "hello"
easydict q "bonjour" --from fr --to en --window mini
```

### `action` — Trigger global shortcut actions

Supports `input-translate`, `snip-translate`, `select-translate`, `pasteboard-translate`, `silent-screenshot-ocr`, `screenshot-ocr`, `pasteboard-ocr`, `show-mini-window`, `show-ocr-window`, `polish-and-replace`, `translate-and-replace`, and `toggle-auto-select-text`.

### `services` — List services

Lists available or enabled services with their IDs, status, streaming support, and display names. Supports `--enabled`, `--window <fixed|mini|main>`, and `--json`.

### `history` and `favorites` (alias `fav`)

- `easydict history [list] [-s/--search <keyword>] [-l/--limit <n>] [--json]`
- `easydict history export [--json]` (CSV by default) / `easydict history clear`
- `easydict favorites [list|add|remove|export|clear]`

### `anki` — Send lookup results to Anki

```sh
easydict anki add "ephemeral" -s apple
```

### `status` — App and socket status

```sh
easydict status --json
```
