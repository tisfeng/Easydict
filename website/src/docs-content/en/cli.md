---
title: "Command Line Tool (CLI)"
---

Easydict ships with a native `easydict` command-line interface (with a short alias **`edict`**) that talks directly to the running app over a local Unix domain socket (no HTTP server required). It exposes translation, text polishing, OCR, text-to-speech, selected-text reading, query windows, history/favorites, and AnkiConnect export for terminal workflows, file processing, shell pipelines, Raycast/Alfred, and scripts.

## Setup

In **Easydict → Settings → General → Integrations**, turn on **Enable command line tool**. macOS may ask for administrator authorization to create symbolic links at `/usr/local/bin/easydict` and `/usr/local/bin/edict` (if `/usr/local/bin/edict` is already occupied by another tool, it is left untouched and `easydict` is still installed). Turning the switch off removes the command entries without uninstalling Easydict.

For manual setup (assuming Easydict is in `/Applications`):

```sh
cli="/Applications/Easydict.app/Contents/MacOS/easydict-cli"
for name in easydict edict; do
  link="/usr/local/bin/$name"
  [ -x "$cli" ] && [ ! -e "$link" ] && [ ! -L "$link" ] && ln -sh "$cli" "$link"
done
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

## Common text input and output options

`translate`, `polish`, `detect`, `speak`, `query`, and `anki add` all accept one text input source:

- Positional arguments: `edict translate "Hello, world!"`
- UTF-8 text file: `-i, --input <path>`
- Standard input (pipe or `-`): `echo "Bonjour" | edict translate --to en`
- Clipboard: `--clipboard`
- Selected text in the frontmost app: `--selected`

Output format and file saving:

- `--format <text|json|jsonl>`: choose output format (`text` default; shorthands: `--json`, `--jsonl`)
- `-o, --output <path>`: write text, streaming output, or JSON to a file path (`translate`/`polish` stream incrementally by default)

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
| `-i, --input <path>` | Read input text from a UTF-8 file |
| `--clipboard` / `--selected` | Read input from clipboard or current selection |
| `-o, --output <path>` | Write text or JSON output to a file path |
| `--format <text\|json\|jsonl>` | Output format (`text` default; shorthands: `--json`, `--jsonl`) |
| `--copy` | Copy the translated output to the macOS clipboard |
| `--record` | Save the translation to the vocabulary notebook. First enable Vocabulary Notebook in Settings → General → Integrations. |
| `--favorite` / `--fav` | Save the translation directly to Easydict favorites (single-service mode) |
| `--anki` | Add the translation result to Anki via AnkiConnect (single-service mode) |

Vocabulary Notebook is off by default. When it is off, `--record` saves nothing. The release app appends entries to
`~/Library/Application Support/com.izual.Easydict/Vocabulary/words.jsonl` by default. If you select another folder in Integrations, the app writes to `words.jsonl` in that folder.

```sh
edict translate "Hello, world!" --to zh-Hans
edict t "hello" -s deepl -s google
edict t -i article.txt --to zh-Hans -o article_zh.txt
edict t -i article.txt -s deepl --format json -o result.json
edict t "hello" --all --window mini
edict t --clipboard --copy
```

### `polish` (alias `p`) — Silent text polishing

Polishes text using the built-in `Polishing` service by default, or another AI service via `-s`. Supports `-i/--input`, `--clipboard`, `--selected`, `-f/--from`, `-o/--output`, `--format <text|json|jsonl>`, `--stream`/`--no-stream`, `--copy`, `--json`, and `--jsonl`.

```sh
edict polish "This sentence need better grammar."
edict p -i draft.md -o polished.md
```

### `summary` (alias `sum`) & `explain` (alias `exp`) — AI summarization and explanation

Uses the built-in `Summary` and `Explain` services with the same streaming, file I/O, clipboard, and format options as `polish`.

```sh
edict summary -i article.md -o summary.md
edict explain "spill the tea"
```

### `ocr` — Image and screenshot OCR

Recognizes text from a file, stdin, `--clipboard`, or `--screenshot`. Supports `-f/--from`, `--engine <id|name>`, `--translate` (with `-t/--to`, `-s/--service`), `-o/--output`, `--format <text|json>`, `--copy`, and `--json`.

```sh
edict ocr example.png
edict ocr --clipboard --copy
edict ocr --screenshot --translate --to zh-Hans -s deepl -o translated.txt
edict ocr formula.png --engine openai --format json -o formula.json
```

### `detect` — Language detection

Detects the language of input text and returns its BCP-47 code. Supports `-i/--input`, `--clipboard`, `--selected`, `-o/--output`, `--format <text|json>`, and `--json`.

```sh
edict detect "Bonjour tout le monde"
```

### `selected-text` — Read selected text

Reads the currently selected text from the frontmost application (requires Accessibility permission). Supports `-o/--output`, `--format <text|json>`, and `--json`.

### `speak` (alias `tts`) — Text-to-speech

Speaks text aloud using Easydict's TTS configuration. Supports `-i/--input`, `-l/--lang`, `-s/--service` (`mili-tts`/`apple`/`youdao`/`google`/`bing`/`baidu`), `--accent`, `--clipboard`, `--selected`, `--no-wait`, and `--json`.

Omit `-s` to use the app’s English word, default, and fallback preferences. With Mili TTS (`-s mili-tts`), language detection and speech synthesis stay on your Mac. Apple handles British English and unsupported languages. `--voice` and `--rate` override app settings for this request only.

All services support `--rate` (0.6–1.6). Use `--voice` with `-s mili-tts` to select `suqing`, `linxi`, or `luchuan`. List speech services with `services --tts`.

```sh
edict speak "Hello, world!"
edict speak "你好，Easydict" -s mili-tts --voice suqing --rate 0.8
edict tts "Good morning." -s mili-tts -l en --accent us --voice linxi
edict services --tts
edict speak "ephemeral" -l en -s youdao --accent us
```

### `query` (alias `q`) — Open a query window

Opens an Easydict window pre-filled with text or an image. Supports `-i/--input`, `--image <path>`, `-f/--from`, `-t/--to`, `--window <fixed|mini|main>`, `--clipboard`, `--selected`, `--no-auto-query`, and `--json`.

```sh
edict query "hello"
edict q "bonjour" --from fr --to en --window mini
```

### `action` — Trigger global shortcut actions

Supports `input-translate`, `snip-translate`, `select-translate`, `pasteboard-translate`, `silent-screenshot-ocr`, `screenshot-ocr`, `pasteboard-ocr`, `show-mini-window`, `show-ocr-window`, `polish-and-replace`, `translate-and-replace`, and `toggle-auto-select-text`.

### `services` — List services

Lists available or enabled services with IDs, status, streaming support, display names, and `[ocr,tts]` capability tags. Supports `--enabled`, `--window <fixed|mini|main>`, `--ocr`, `--tts`, `-o/--output`, `--format <text|json>`, and `--json`.

### `languages` (alias `lang`) — List supported language codes

Lists all supported BCP-47 language codes and names. Supports `-s/--search`, `-o/--output`, `--format <text|json>`, and `--json`.

### `history` and `favorites` (alias `fav`)

- `edict history [list] [-s/--search <keyword>] [-l/--limit <n>] [--format <text|json>] [-o/--output <path>]`
- `edict history export [--json] [-o/--output <path>]` (CSV by default) / `edict history clear`
- `edict favorites [list|add|remove|export|clear]`

### `anki` — Send lookup results to Anki

Supports `-i/--input`, `--clipboard`, `--selected`, `-s/--service`, `-f/--from`, `-t/--to`, `-o/--output`, `--format <text|json>`, and `--json`.

```sh
edict anki add "ephemeral" -s apple
```

### `status` — App and socket status

Supports `-o/--output`, `--format <text|json>`, and `--json`.

```sh
edict status --json
```
