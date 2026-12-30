/**
 * Easydict Plugin SDK — API v1 TypeScript Definitions (Phase 1–3)
 *
 * Runtime Environment:
 * - macOS native JavaScriptCore (ES2022+ with async/await & async generators)
 * - Runs inside an isolated, sandboxed XPC service (`PluginRunner.xpc`)
 * - All network requests and host capabilities are host-proxied and subject to manifest permissions
 *
 * Explicitly NOT Supported (DO NOT USE):
 * - No DOM / Browser globals (`window`, `document`, `localStorage`, `XMLHttpRequest`, `WebSocket`)
 * - No Node.js built-ins (`fs`, `path`, `os`, `child_process`, `http`, `https`, `crypto`, `Buffer`, `process`, `require`)
 * - No arbitrary filesystem access, shell execution, or direct socket connections
 * - No access to Easydict built-in service credentials or Easydict's own Vapor HTTP server port
 */

// ============================================================================
// Public Protocol (apiVersion: 1)
// ============================================================================

/**
 * Standard BCP-47 / Easydict language identifier (e.g. "auto", "en", "zh-Hans", "zh-Hant", "ja", "ko").
 */
export type PluginLanguageCode = string;

/**
 * Classification of the queried text, evaluated by the host.
 */
export type PluginQueryType = "word" | "sentence" | "paragraph" | "text";

/**
 * Context metadata provided alongside a query.
 */
export interface PluginQueryContext {
  /** Whether the input is likely a single word or short lexical entry. */
  readonly isWord?: boolean;
  /** Host-evaluated query classification. */
  readonly queryType?: PluginQueryType;
  /** Current Easydict UI locale (e.g. "zh-Hans", "en"). */
  readonly appLocale?: string;
}

/**
 * Standardized query payload passed to `translate(query)`.
 */
export interface PluginQuery {
  /** Source text to translate or look up. */
  readonly text: string;
  /** Source language code, or "auto" when auto-detection is requested. */
  readonly from: PluginLanguageCode;
  /** Target language code. */
  readonly to: PluginLanguageCode;
  /** Optional query context metadata. */
  readonly context?: PluginQueryContext;
  /** Abort signal triggered when the user cancels or starts a newer query. */
  readonly signal?: AbortSignal;
}

/**
 * Pronunciation / phonetic entry for dictionary results.
 */
export interface WordPhonetic {
  /** Phonetic transcription text without surrounding slashes (e.g. "həˈloʊ"). */
  text: string;
  /** Accent or dialect label (e.g. "US", "UK", "Pinyin"). */
  accent?: string;
  /** Optional HTTPS audio URL for pronunciation playback. */
  audioUrl?: string;
}

/**
 * Part-of-speech grouped dictionary definition.
 */
export interface WordDefinition {
  /** Part of speech label (e.g. "n.", "v.", "adj."). */
  partOfSpeech?: string;
  /** List of meanings under this part of speech. */
  meanings: string[];
  /** Optional usage example sentences. */
  examples?: string[];
}

/**
 * Inflected or related word form (e.g. plural, past tense, comparative).
 */
export interface WordForm {
  /** Form label (e.g. "plural", "past", "comparative"). */
  name: string;
  /** Inflected word value. */
  value: string;
}

/**
 * Bilingual or monolingual usage example.
 */
export interface WordExample {
  /** Original example sentence. */
  source: string;
  /** Optional translated sentence. */
  target?: string;
}

/**
 * Structured dictionary payload decoupled from Easydict's internal `QueryResult`.
 */
export interface PluginDictionaryResult {
  /** Headword or canonical lemma. */
  word?: string;
  /** Phonetic transcriptions. */
  phonetics?: WordPhonetic[];
  /** Grouped definitions. */
  definitions?: WordDefinition[];
  /** Word inflections and morphological forms. */
  forms?: WordForm[];
  /** Usage examples. */
  examples?: WordExample[];
  /** Synonyms list. */
  synonyms?: string[];
  /** Antonyms list. */
  antonyms?: string[];
}

/**
 * Standardized translation/dictionary result returned by `translate(query)`.
 * Mapped to Easydict's internal `QueryResult` via `PluginResultMapper`.
 */
export interface PluginTranslationResult {
  /** Primary translated text or concise summary. */
  text: string;
  /** Optional detected source language code. */
  detectedLanguage?: PluginLanguageCode;
  /** Optional structured dictionary details. */
  dictionary?: PluginDictionaryResult;
}

/**
 * Incremental chunk yielded by a streaming `async function* translate(query)` service
 * when `services[].streaming` is `true` in `manifest.json`.
 */
export interface PluginStreamChunk {
  /** Incremental UTF-8 text delta to append to the rendered translation. */
  readonly delta: string;
  /** Optional detected source language code (may be emitted on any chunk). */
  readonly detectedLanguage?: PluginLanguageCode;
  /** Optional structured dictionary payload (typically emitted on the final chunk). */
  readonly dictionary?: PluginDictionaryResult;
}

/**
 * Non-streaming Service plugin entry point.
 */
export type TranslateHandler = (
  query: PluginQuery
) => Promise<PluginTranslationResult> | PluginTranslationResult;

/**
 * Streaming Service plugin entry point (`services[].streaming: true`).
 * Yields `{ delta: string }` chunks incrementally and may optionally return a final `PluginTranslationResult`.
 */
export type TranslateStreamHandler = (
  query: PluginQuery
) => AsyncGenerator<PluginStreamChunk, PluginTranslationResult | void, unknown>;

// ============================================================================
// Phase 2: Action Plugins
// ============================================================================

/**
 * UI surface from which an Action plugin can be triggered.
 * `"query-result"` (and its `"result"` alias) is active in Phase 2;
 * `"input-text"` and `"selection"` are reserved for future surfaces.
 */
export type PluginActionSurface = "query-result" | "input-text" | "selection";

/**
 * Read-only snapshot of the active query result passed to an Action handler
 * when triggered on a result card (`when.hasResult: true`).
 */
export interface PluginActionResultSnapshot {
  /** Service identifier that produced this result, if available. */
  readonly serviceId?: string;
  /** Human-readable service name, if available. */
  readonly serviceName?: string;
  /** Primary translated text or summary. */
  readonly text: string;
  /** Detected source language code, if available. */
  readonly detectedLanguage?: PluginLanguageCode;
  /** Structured dictionary details, if present. */
  readonly dictionary?: PluginDictionaryResult;
}

/**
 * Context payload passed to an Action plugin handler declared in `manifest.json` (`actions[].handler`).
 * Visibility predicates (`when: { hasResult, queryType }`) are evaluated host-side before invocation.
 * Basic query fields (`text`, `from`, `to`, `queryType`) and `result` snapshots are provided
 * automatically to result-surface actions without declaring `permissions.context`, which is
 * reserved for extended context metadata.
 */
export interface PluginActionContext {
  /** Action ID from `manifest.json` (`actions[].id`). */
  readonly actionId: string;
  /** Surface where the user triggered the action. */
  readonly surface: PluginActionSurface;
  /** Source text from the query input or selection. */
  readonly text: string;
  /** Source language code, if known. */
  readonly from?: PluginLanguageCode;
  /** Target language code, if known. */
  readonly to?: PluginLanguageCode;
  /** Host-classified query type (e.g. "word", "sentence"). */
  readonly queryType?: PluginQueryType;
  /** Active query result snapshot, present when invoked with a result. */
  readonly result?: PluginActionResultSnapshot;
  /** Current Easydict UI locale (e.g. "zh-Hans", "en"). */
  readonly appLocale?: string;
  /** Abort signal triggered if the action is cancelled or times out. */
  readonly signal?: AbortSignal;
}

/**
 * Action plugin handler function referenced by `actions[].handler` in `manifest.json`.
 */
export type ActionHandler = (context: PluginActionContext) => Promise<void> | void;

// ============================================================================
// Controlled Host-Proxied Fetch & Streaming HTTP
// ============================================================================

export type PluginHTTPMethod = "GET" | "POST" | "PUT" | "PATCH" | "DELETE" | "HEAD";

/**
 * Host-injected credential configuration referencing a `type: "secret"` option key
 * stored in macOS Keychain. The plaintext secret never enters JavaScript.
 */
export type PluginFetchAuth =
  | {
      /** Injects `Authorization: Bearer <secret>`. */
      type: "bearer";
      /** Option key declared with `type: "secret"` in `manifest.json`. */
      secret: string;
    }
  | {
      /** Injects a custom request header using the secret value. */
      type: "header";
      /** HTTP header name (e.g. "X-API-Key", "Ocp-Apim-Subscription-Key"). */
      name: string;
      /** Option key declared with `type: "secret"` in `manifest.json`. */
      secret: string;
      /** Optional value prefix prepended before the secret (e.g. "DeepL-Auth-Key "). */
      prefix?: string;
    }
  | {
      /** Appends a query parameter with the secret value. */
      type: "query";
      /** Query parameter name (e.g. "key", "appid"). */
      name: string;
      /** Option key declared with `type: "secret"` in `manifest.json`. */
      secret: string;
    };

export interface PluginFetchInit {
  /** HTTP method (must match manifest `permissions.network`). Defaults to `"GET"`. */
  method?: PluginHTTPMethod;
  /** Plain key-value HTTP headers. */
  headers?: Record<string, string>;
  /** UTF-8 request body string (e.g. `JSON.stringify(...)` or `URLSearchParams.toString()`). */
  body?: string;
  /** Request timeout in milliseconds (default 15000, clamped by host policy). */
  timeoutMs?: number;
  /** Optional AbortSignal to cancel the host-proxied request. */
  signal?: AbortSignal;
  /** Host-side Keychain credential injection directive. */
  auth?: PluginFetchAuth;
}

export interface PluginHeaders {
  get(name: string): string | null;
  has(name: string): boolean;
  entries(): IterableIterator<[string, string]>;
  forEach(callback: (value: string, key: string) => void): void;
}

export interface PluginResponse {
  /** True if status is in the 200–299 range. */
  readonly ok: boolean;
  /** HTTP status code. */
  readonly status: number;
  /** HTTP status text. */
  readonly statusText: string;
  /** Final URL after allowed redirects. */
  readonly url: string;
  /** Response headers (Set-Cookie is stripped; app cookies are never shared). */
  readonly headers: PluginHeaders;
  /** Read response body as UTF-8 text (host enforces 5 MB response cap). */
  text(): Promise<string>;
  /** Parse response body as JSON. */
  json<T = unknown>(): Promise<T>;
  /** Read response body as an ArrayBuffer. */
  arrayBuffer(): Promise<ArrayBuffer>;
}

/**
 * Host-proxied streaming HTTP client (`easydict.http`).
 * Subject to the same `permissions.network` allowlist, redirect re-validation,
 * `VaporServer` hard block, and cancellation rules as `fetch()`.
 */
export interface EasydictHTTP {
  /**
   * Perform a streaming HTTP request and yield decoded UTF-8 text chunks as they arrive
   * (e.g. SSE `data:` frames or NDJSON lines from local LLMs / streaming APIs).
   * Throws on network policy violation, cancellation, or non-2xx HTTP status.
   */
  stream(url: string, init?: PluginFetchInit): AsyncIterable<string>;
}

// ============================================================================
// Host Namespace (`easydict`)
// ============================================================================

/**
 * Reference to a Keychain-managed secret option for host-side signing helpers.
 */
export interface PluginSecretRef {
  /** Option key declared with `type: "secret"` in `manifest.json`. */
  readonly secretRef: string;
}

export type PluginHashInput = string | PluginSecretRef | ReadonlyArray<string | PluginSecretRef>;
export type PluginDigestEncoding = "hex" | "base64";

export interface EasydictEnv {
  /** Current Easydict app version (e.g. "2.31.0"). */
  readonly appVersion: string;
  /** Current plugin ID from `manifest.json`. */
  readonly pluginId: string;
  /** Current plugin version from `manifest.json`. */
  readonly pluginVersion: string;
  /** Active plugin API version (`1`). */
  readonly apiVersion: 1;
  /** Active Easydict UI locale. */
  readonly locale: string;
  /** Host platform identifier (`"macos"`). */
  readonly platform: "macos";
}

export interface EasydictOptions {
  /** Get a configured option value by key (non-secret options). */
  get<T = string | number | boolean>(key: string): T | undefined;
  /** Get a string option value. */
  getString(key: string): string | undefined;
  /** Get a boolean option value. */
  getBoolean(key: string): boolean | undefined;
  /** Get a numeric option value. */
  getNumber(key: string): number | undefined;
  /**
   * Read a plugin's own secret option value directly.
   * ONLY available when `manifest.json` explicitly declares
   * `permissions.secrets.allowDirectRead: true` and the user approved the install warning.
   * Never provides access to Easydict built-in service credentials.
   */
  getSecret(key: string): Promise<string | undefined>;
}

export interface EasydictLogger {
  debug(message: string, details?: Record<string, unknown>): void;
  info(message: string, details?: Record<string, unknown>): void;
  warn(message: string, details?: Record<string, unknown>): void;
  error(message: string, details?: Record<string, unknown>): void;
}

/**
 * Host-side cryptographic and signing helpers for signature-based APIs
 * (e.g. Baidu, Youdao, Volcano, enterprise intranet APIs).
 * Accepts `{ secretRef }` so Keychain secrets can participate in signing without entering JS.
 */
export interface EasydictCrypto {
  /** Compute HMAC-SHA256 digest using a secret reference or string key. */
  hmacSha256(
    key: string | PluginSecretRef,
    message: PluginHashInput,
    encoding?: PluginDigestEncoding
  ): Promise<string>;
  /** Compute SHA-256 digest over concatenated string/secretRef parts. */
  sha256(input: PluginHashInput, encoding?: PluginDigestEncoding): Promise<string>;
  /** Compute MD5 digest over concatenated string/secretRef parts (for legacy signing APIs). */
  md5(input: PluginHashInput, encoding?: PluginDigestEncoding): Promise<string>;
}

// ============================================================================
// Phase 3: Host Capabilities (Permission-Gated)
// ============================================================================

/**
 * Isolated per-plugin key-value persistence under `PluginData/<plugin-id>/`.
 * Requires `permissions.storage: true`. Values must be JSON-serializable and obey host quota limits.
 */
export interface EasydictStorage {
  /** Read a stored JSON value by key, or `undefined` if absent. */
  get<T = unknown>(key: string): Promise<T | undefined>;
  /** Store a JSON-serializable value under key (enforces per-plugin size quota). */
  set(key: string, value: unknown): Promise<void>;
  /** Remove a single key from plugin storage. */
  remove(key: string): Promise<void>;
  /** List all stored keys for this plugin. */
  keys(): Promise<string[]>;
  /** Delete all stored keys for this plugin. */
  clear(): Promise<void>;
}

export type PluginToastStyle = "info" | "success" | "warning" | "error";

export interface PluginUIQueryOptions {
  /** Optional source language code (defaults to `"auto"`). */
  from?: PluginLanguageCode;
  /** Optional target language code. */
  to?: PluginLanguageCode;
}

/**
 * Controlled host UI feedback and query navigation APIs.
 * Requires `permissions.ui: true`.
 */
export interface EasydictUI {
  /** Display a brief non-blocking toast notification in Easydict. */
  showToast(message: string, style?: PluginToastStyle): Promise<void>;
  /** Present read-only formatted text in a host-managed sheet/panel. */
  showText(title: string, text: string): Promise<void>;
  /** Trigger a new query in the Easydict query window with the given text. */
  query(text: string, options?: PluginUIQueryOptions): Promise<void>;
}

/**
 * Write-only clipboard bridge.
 * Requires `permissions.clipboard: true`. Reading the user's clipboard is intentionally not exposed.
 */
export interface EasydictClipboard {
  /** Copy UTF-8 plain text to the macOS pasteboard. */
  writeText(text: string): Promise<void>;
}

export interface PluginServiceTranslateOptions {
  /**
   * Required built-in service identifier, matched case-insensitively
   * (e.g. `"google"`, `"apple"`, `"bing"`, `"deepl"`).
   */
  serviceId: string;
  /** Source language code (defaults to `"auto"`). */
  from?: PluginLanguageCode;
  /** Target language code (defaults to `"en"`). */
  to?: PluginLanguageCode;
}

/**
 * Controlled access to Easydict's built-in translation, language detection, and TTS services.
 * Requires `permissions.services: true`.
 * Host enforces built-in-only routing and anti-recursion guards (plugins cannot call other plugins).
 */
export interface EasydictServices {
  /**
   * Translate text using a specified Easydict built-in service (never invokes plugins).
   * `options.serviceId` must be specified and is matched case-insensitively
   * (e.g. `"google"`, `"apple"`, `"bing"`, `"deepl"`).
   */
  translate(text: string, options: PluginServiceTranslateOptions): Promise<PluginTranslationResult>;
  /** Detect the language of the given text using Easydict's built-in detector. */
  detectLanguage(text: string): Promise<PluginLanguageCode>;
  /** Speak text aloud using Easydict's built-in TTS engine. */
  speak(text: string, language?: PluginLanguageCode): Promise<void>;
}

export interface PluginVocabularyEntry {
  /** Word or short phrase to save. */
  word: string;
  /** Primary translation or meaning. */
  translation?: string;
  /** Optional phonetic transcription. */
  phonetics?: string;
  /** Optional user or plugin notes. */
  notes?: string;
  /** Optional source language code. */
  sourceLanguage?: PluginLanguageCode;
  /** Optional target language code. */
  targetLanguage?: PluginLanguageCode;
}

/**
 * Vocabulary book bridge.
 * Requires `permissions.vocabulary: true`.
 */
export interface EasydictVocabulary {
  /** Add an entry to the user's vocabulary collection. */
  add(entry: PluginVocabularyEntry): Promise<void>;
}

export interface EasydictHost {
  readonly env: EasydictEnv;
  readonly options: EasydictOptions;
  readonly log: EasydictLogger;
  readonly crypto: EasydictCrypto;
  readonly http: EasydictHTTP;
  readonly storage: EasydictStorage;
  readonly ui: EasydictUI;
  readonly clipboard: EasydictClipboard;
  readonly services: EasydictServices;
  readonly vocabulary: EasydictVocabulary;
}

// ============================================================================
// Global Runtime Surface (JSC Sandbox)
// ============================================================================

declare global {
  /** Easydict host API namespace. */
  const easydict: EasydictHost;

  /**
   * Controlled host-proxied fetch.
   * Enforces manifest origin/method/path allowlist, redirect re-validation,
   * 5 MB response cap, and strictly blocks Easydict's own Vapor HTTP server port.
   */
  function fetch(url: string, init?: PluginFetchInit): Promise<PluginResponse>;

  /**
   * Plugin entry point invoked by Easydict for Service queries.
   * May be a standard `async function translate(query)` returning `PluginTranslationResult`,
   * or an `async function* translate(query)` yielding `PluginStreamChunk` when `services[].streaming` is `true`.
   */
  function translate(
    query: PluginQuery
  ):
    | Promise<PluginTranslationResult>
    | PluginTranslationResult
    | AsyncGenerator<PluginStreamChunk, PluginTranslationResult | void, unknown>;

  // Core Web APIs provided inside PluginRunner.xpc
  interface Console {
    log(...args: unknown[]): void;
    info(...args: unknown[]): void;
    warn(...args: unknown[]): void;
    error(...args: unknown[]): void;
  }
  const console: Console;

  class URLSearchParams {
    constructor(init?: string | Record<string, string> | ReadonlyArray<[string, string]> | URLSearchParams);
    append(name: string, value: string): void;
    delete(name: string): void;
    get(name: string): string | null;
    getAll(name: string): string[];
    has(name: string): boolean;
    set(name: string, value: string): void;
    sort(): void;
    toString(): string;
    entries(): IterableIterator<[string, string]>;
    keys(): IterableIterator<string>;
    values(): IterableIterator<string>;
    [Symbol.iterator](): IterableIterator<[string, string]>;
  }

  class URL {
    constructor(url: string, base?: string | URL);
    href: string;
    readonly origin: string;
    protocol: string;
    username: string;
    password: string;
    host: string;
    hostname: string;
    port: string;
    pathname: string;
    search: string;
    readonly searchParams: URLSearchParams;
    hash: string;
    toString(): string;
    toJSON(): string;
  }

  class TextEncoder {
    readonly encoding: "utf-8";
    encode(input?: string): Uint8Array;
  }

  class TextDecoder {
    constructor(label?: "utf-8" | "utf8", options?: { fatal?: boolean; ignoreBOM?: boolean });
    readonly encoding: string;
    readonly fatal: boolean;
    readonly ignoreBOM: boolean;
    decode(input?: ArrayBuffer | ArrayBufferView): string;
  }

  function atob(data: string): string;
  function btoa(data: string): string;

  function setTimeout(handler: () => void, timeoutMs?: number): number;
  function clearTimeout(handle: number): void;

  interface AbortSignal {
    readonly aborted: boolean;
    readonly reason: unknown;
    addEventListener(type: "abort", listener: () => void): void;
    removeEventListener(type: "abort", listener: () => void): void;
  }

  class AbortController {
    readonly signal: AbortSignal;
    abort(reason?: unknown): void;
  }
}
