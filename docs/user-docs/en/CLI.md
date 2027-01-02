# Command Line Tool (CLI)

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

`translate`, `polish`, `summary`, `explain`, `detect`, `speak`, `query`, and `anki add` all accept one text input source:

- Positional arguments: `edict translate "Hello, world!"`
- UTF-8 text file: `-i, --input <path>` (e.g. `edict t -i article.txt --to zh-Hans`)
- Standard input (pipe or `-`): `echo "Bonjour" | edict translate --to en`
- Clipboard: `--clipboard`
- Selected text in the frontmost app: `--selected`

The following output options apply to `translate`, `polish`, `summary`, `explain`, `ocr`, `detect`, `selected-text`, `services`, `languages`, `history list`, `favorites list`, `anki add`, and `status`.

- `--format <text|json|jsonl>` defaults to plain text. Translation, polishing, summary, and explanation also support `jsonl`. Use `--json` or `--jsonl` as shortcuts.
- `-o, --output <path>` writes to a file. Streaming starts with the first chunk and may leave partial output on failure. Use `--no-stream` or `--format json` to write only on completion.

---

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

Vocabulary Notebook is off by default. If it is off, `--record` does not save entries. The release app uses
`~/Library/Application Support/com.izual.Easydict/Vocabulary/words.jsonl` by default. If you select another folder in Integrations, the app writes to `words.jsonl` in that folder.

Batch translation reports each result or error. It exits with `0` if at least one service succeeds. It exits with a nonzero status if all fail or if `--all` finds no enabled services in the selected window. If `--anki` fails to create a note, the command keeps the translation and exits with a nonzero status.

Examples:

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

### `polish` (alias `p`) — Silent text polishing

Polishes text using the built-in `Polishing` service by default, or another AI service via `-s`.

| Option | Description |
| --- | --- |
| `-s, --service <id\|name>` | Polishing or chat service ID/name (default: `Polishing`) |
| `-f, --from <code\|auto>` | Source language code (default: `auto`) |
| `-i, --input <path>` | Read input text from a UTF-8 file |
| `--clipboard` / `--selected` | Read input from clipboard or current selection |
| `-o, --output <path>` | Write polished output to a file path (streams live by default under `--stream`) |
| `--format <text\|json\|jsonl>` | Output format (`text` default; shorthands: `--json`, `--jsonl`) |
| `--stream` / `--no-stream` | Stream output incrementally (default: on) |
| `--copy` | Copy the polished text to the clipboard |

Examples:

```sh
edict polish "This sentence need better grammar."
edict p --clipboard --copy
```

### `summary` (alias `sum`) & `explain` (alias `exp`) — AI summarization and explanation

Uses the built-in `Summary` and `Explain` services (or a chat service via `-s`), with the same options as `polish`: `-i/--input`, `--clipboard`, `--selected`, `-f/--from`, `-o/--output` (streaming by default), `--format <text|json|jsonl>`, `--stream`/`--no-stream`, and `--copy`.

```sh
edict summary -i article.md -o summary.md
edict explain "spill the tea"
cat error.log | edict exp --copy
```

### `ocr` — Image and screenshot OCR

Recognizes text from a file, stdin, clipboard image, or interactive screenshot, with optional engine override and immediate translation.

| Option | Description |
| --- | --- |
| `<imagePath>` | Image file path, or `-` to read raw image bytes from stdin |
| `--clipboard` | Recognize text from the current clipboard image |
| `--screenshot` | Start interactive screenshot capture and output recognized text |
| `-f, --from <code\|auto>` | Source language code (default: `auto`) |
| `--engine <id\|name>` | OCR engine ID or display name (e.g. `apple`, `openai`); defaults to the app OCR setting |
| `--translate` | Translate the recognized text immediately after OCR |
| `-t, --to <code>` | Target language code when used with `--translate` |
| `-s, --service <id\|name>` | Translation service when used with `--translate` |
| `--copy` | Copy recognized (or translated) text to the clipboard |
| `-o, --output <path>` | Write recognized/translated text or JSON to a file path |
| `--format <text\|json>` | Output format (`text` default; shorthand: `--json`) |

Examples:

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
easydict detect --clipboard --json
```

### `selected-text` — Read selected text

Reads the currently selected text from the frontmost application (requires Accessibility permission). Supports `--json`.

```sh
easydict selected-text
```

### `speak` (alias `tts`) — Text-to-speech

Speaks text aloud using Easydict's TTS configuration. Press `Ctrl+C` to stop playback.

Omit `-s` to use the app’s English word, default, and fallback preferences. With Mili TTS (`-s mili-tts`), language detection and speech synthesis stay on your Mac. Apple handles British English and unsupported languages. `--voice` and `--rate` override app settings for this request only.

| Option | Description |
| --- | --- |
| `-l, --lang <code>` | Language BCP-47 code (default: auto-detected) |
| `-s, --service <id\|name>` | TTS service ID (e.g. `mili-tts`, `apple`, `youdao`, `google`, `bing`, `baidu`) |
| `--rate <rate>` | Speech rate from 0.6 to 1.6 for any service |
| `--voice <voice>` | Use `suqing`, `linxi`, or `luchuan` with `-s mili-tts` |
| `--accent <accent>` | Optional accent (for example: `us`, `uk`) |
| `-i, --input <path>` | Read input text from a UTF-8 file |
| `--clipboard` / `--selected` | Read input from clipboard or current selection |
| `--no-wait` | Return immediately without waiting for playback to finish |
| `--json` | Output structured JSON |

Examples:

```sh
easydict speak "Hello, world!"
edict speak "你好，Easydict" -s mili-tts --voice suqing --rate 0.8
edict tts "Good morning." -s mili-tts -l en --accent us --voice linxi
edict services --tts
easydict speak "ephemeral" -l en -s youdao --accent us
easydict tts --clipboard --no-wait
```

### `query` (alias `q`) — Open a query window

Opens an Easydict window pre-filled with text or an image.

| Option | Description |
| --- | --- |
| `--image <path>` | Open and OCR an image file in the query window |
| `-f, --from <code\|auto>` | Source language for the query window |
| `-t, --to <code\|auto>` | Target language for the query window |
| `--window <fixed\|mini\|main>` | Target window (`fixed`, `mini`, or `main`) |
| `-i, --input <path>` | Read input text from a UTF-8 file |
| `--clipboard` / `--selected` | Read input from clipboard or current selection |
| `--no-auto-query` | Fill the input without starting translation automatically |
| `--json` | Output structured JSON |

Examples:

```sh
easydict query "hello"
easydict q "bonjour" --from fr --to en --window mini
easydict q --image screenshot.png
```

### `action` — Trigger global shortcut actions

Triggers built-in Easydict global actions (supports `--json`):

- `input-translate`, `snip-translate`, `select-translate`, `pasteboard-translate`
- `silent-screenshot-ocr`, `screenshot-ocr`, `pasteboard-ocr`
- `show-mini-window`, `show-ocr-window`
- `polish-and-replace`, `translate-and-replace`, `toggle-auto-select-text`

```sh
easydict action snip-translate
easydict action silent-screenshot-ocr
```

### `services` — List services

Lists available or enabled services with their IDs, status, streaming support, and display names.

| Option | Description |
| --- | --- |
| `--enabled` | Only show services enabled in the target window |
| `--window <fixed\|mini\|main>` | Window profile to inspect (default: `fixed`) |
| `--ocr` / `--tts` | Filter to services supporting OCR (`ocr --engine`) or TTS (`speak -s`) |
| `-o, --output <path>` | Write list or JSON to a file path |
| `--format <text\|json>` | Output format (`text` default; shorthand: `--json`) |

```sh
edict services --enabled
edict services --ocr
edict services --tts
edict services --enabled --window mini --json
```

### `languages` (alias `lang`) — List supported language codes

Lists all supported BCP-47 language codes and names. Supports `-s/--search <keyword>`, `-o/--output`, `--format <text|json>`, and `--json`:

```sh
edict languages
edict lang --search chinese
```

### `history` — Query history

Inspect, search, export, or clear query history:

- `edict history [list] [-s/--search <keyword>] [-l/--limit <n>] [--format <text|json>] [--json] [-o/--output <path>]`
- `edict history export [-s/--search <keyword>] [-l/--limit <n>] [--json] [-o/--output <path>]` (CSV by default)
- `edict history clear [--json]`

### `favorites` (alias `fav`) — Favorites management

Manage saved favorite entries:

- `edict favorites [list] [-s/--search <keyword>] [-l/--limit <n>] [--format <text|json>] [--json] [-o/--output <path>]`
- `edict favorites add <text> [-f/--from <code>] [-t/--to <code>] [--translation <text>] [--json]`
- `edict favorites remove [<text>] [--id <uuid>] [--json]`
- `edict favorites export [-s/--search <keyword>] [-l/--limit <n>] [--json] [-o/--output <path>]` (CSV by default)
- `edict favorites clear [--json]`

### `anki` — Send lookup results to Anki

Uses your configured AnkiConnect endpoint, deck, model, and field mappings. Supports `-i/--input`, `--clipboard`, `--selected`, `-s/--service`, `-f/--from`, `-t/--to`, `-o/--output`, `--format <text|json>`, and `--json`:

```sh
edict anki add "ephemeral"
edict anki add "ephemeral" -s apple --format json -o anki.json
edict anki add --clipboard
```

### `status` — App and socket status

Displays the connected Easydict bundle identifier, version, socket path, and HTTP server status. Supports `-o/--output`, `--format <text|json>`, and `--json`:

```sh
easydict status --json
```
