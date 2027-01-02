# Easydict Services

Easydict can query dictionaries, general translation providers, AI models, and local or
command-line services at the same time. Availability ultimately depends on your macOS version,
network, account access, and the upstream service.

## Access types

The Services settings use these access types:

- **No key**: Easydict does not ask for an API key. A network connection, system component, or
  local program may still be required.
- **Built in**: Uses access provided by the project, without a user-supplied key. It may become
  temporarily unavailable when an upstream service changes.
- **User key**: Requires your own API key, App ID, or secret in the service settings.
- **CLI**: Requires the corresponding command-line tool to be installed and signed in.

> [!NOTE]
> On new installations, query windows enable Youdao, DeepL, and Built-in AI by default. Open Settings → Services to
> add, remove, enable, disable, or reorder services. `CustomOpenAI` supports multiple instances.

## HTTP translation access

With the server running, open Settings → Services → HTTP. New installations start with an empty list. Click + to add one or more services, then turn on each service you want to allow. Turning a service off keeps it in the list. Click − to remove it and revoke access. Adding it again leaves it off.

Upgrades start with an empty list unless you already added services manually. The old server switch and legacy permissions no longer add services. Unreviewed automatic grants are removed. Manually added services keep their switch settings. Window switches control only that window. You can allow Codex (`CodexCLI`) over HTTP without adding it to any window.

To look up local entries, [import and enable an MDict dictionary](./How-to-use-MDict-in-Easydict.md), then add and enable MDict in the HTTP list. Use `POST /translate` with `serviceType: "MDict"` and `queryType: 2`. The `translatedText` field contains plain entry text without dictionary titles or raw HTML. Missing entries and entries without readable text, such as image-only definitions, return `400`. MDict does not support SSE.

The same instance shares account and model settings. CLI default uses the CLI configuration. New requests use the current settings in the app listening on that port. Cached subtitles are not automatically retranslated. If an allowed service fails, check sign-in or validate its key.

Create custom instances in a window list. Grant access separately to `CustomOpenAI` and each `CustomOpenAI#instanceID`. The suffix distinguishes matching names and survives renaming. Removing the last window reference revokes access. If an old ID returns HTTP 400, copy a current ID. See [requests and troubleshooting](./GUIDE.md#local-http-translation-api).

## Dictionaries

| Service | Access | Notes |
| --- | --- | --- |
| Apple Dictionary | No key | Queries dictionaries enabled in the macOS Dictionary app. |
| MDict | No key | Queries user-imported MDX/MDD dictionaries directly. |
| Youdao | No key | Online dictionary and speech. You can select it just for individual English words. |

Choose a default and fallback under Settings → Translation → Speech. The built-in Mili TTS service reads Mandarin, US English and mixed text offline. You don’t need to add it to a query window.

## AI translation

| Service | Access | Setup |
| --- | --- | --- |
| Built-in AI | Built in | Enabled by default and ready to use. |
| OpenAI, DeepSeek, Groq, Zhipu AI, MiniMax, Tencent TokenHub, Gemini, Claude, Baidu Qianfan | User key | Enter the provider’s API key and choose a model available to your account. Qianfan uses the Chat V2 API. |
| Custom OpenAI | User key | Enter an OpenAI-compatible endpoint and key. You can add multiple configurations. |
| Ollama | No key | Run Ollama on this Mac or enter a server URL. |

### Proofread with a local Ollama model

To keep translation and proofreading separate, leave Ollama configured for translation. In Settings → Services, add a Custom OpenAI service and name it “Ollama Proofreading”.

1. Set the endpoint to `http://localhost:11434/v1/chat/completions` and enter the exact name of an installed model, such as `llama3.2:latest`. The default local Ollama server needs no authentication. Enter `ollama` as a placeholder in the API key field.
2. Enable custom prompts. Set the system prompt to “Rewrite the text in its original language for clarity and fluency. Preserve its meaning. Return only the revised text.” Leave the user prompt blank to send the original input.
3. Enable proofreading in the windows where you want it. For proofreading alone, disable the other services in that window.

## CLI

If you already use one of these command-line tools, you can translate with the same account without entering a separate API key.

| Service | Setup in Terminal |
| --- | --- |
| Claude Code | Install Claude Code, run `claude`, and sign in. |
| Codex | Install the Codex CLI and run `codex login`. |
| GitHub Copilot | Install a version with ACP support (for example, `brew install --cask copilot-cli`) and run `copilot login`. |
| Antigravity | Install an ACP-compatible version of `agy` and run `agy` or `agy acp --login`. |

1. Open Settings → Services and add the service.
2. Check the detected CLI path and click Validate.
3. Refresh the model list if needed, then choose a model and a reasoning level where available.

GitHub Copilot and Antigravity run translations separately from your regular chats and keep them out of your chat history.

## AI tools

| Service | Access | Notes |
| --- | --- | --- |
| Polishing | Built in | Polishes the input text with AI. |
| Summary | Built in | Summarizes the input text with AI. |
| Explain | Built in | Explains unfamiliar text in your preferred language. |

## General translation

| Service | Access | Notes |
| --- | --- | --- |
| DeepL, Google Translate, Bing Translate | No key | Requires an internet connection. |
| Apple Translate | No key | Enable offline translation on macOS 15 or later. If it’s off or you use macOS 14, [install the Shortcut](./How-to-use-macOS-system-translation-in-Easydict.md). |
| Baidu Translate, Volcano Translate, Alibaba Translate, Doubao Translate | User key | Enter credentials from the translation provider. |
| NiuTrans, Caiyun | Built in | No personal API key required. |

### Doubao Translate

Use an [Ark API key](https://console.volcengine.com/ark/region:ark+cn-beijing/apiKey) with access to the translation model.
The model field takes a model ID (default `doubao-seed-translation-250915`). Easydict sends requests to
`https://ark.cn-beijing.volces.com/api/v3/responses` automatically.

For HTTP 400, check the model ID and language pair. If a code such as `InvalidParameter` appears below the status,
look it up in the [Ark error reference](https://docs.volcengine.com/docs/ark/error-codes?lang=en).
When reporting the issue, include the code, model ID and language pair. Keep your API key and source text private.

## Configuration tips

1. Keep only a few frequently used services enabled to avoid unnecessary requests for each query.
2. For private or offline workflows, consider Apple Dictionary, MDict, Apple offline translation,
   or Ollama running on this Mac. Disable online services that would query the same text.
3. Check the target language, model, and prompt settings for AI services. Language coverage differs
   between services.
4. If a query fails, first confirm that the service is enabled, then check credentials, CLI login,
   local server URL, and network connectivity.
5. Refer to the provider's current documentation for pricing, free quotas, model names, and regional
   availability.

## Related documentation

- [Complete usage guide](./GUIDE.md)
- [Use Apple Dictionary in Easydict](./How-to-use-macOS-system-dictionary-in-Easydict.md)
- [Use MDict in Easydict](./How-to-use-MDict-in-Easydict.md)
- [Use Apple Translate in Easydict](./How-to-use-macOS-system-translation-in-Easydict.md)
