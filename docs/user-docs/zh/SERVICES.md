# Easydict 服务总览

Easydict 可以同时查询词典、通用翻译、AI 模型和本地/命令行服务。服务可用性最终取决于
macOS 版本、网络环境、账号权限和上游接口状态。

## 使用条件

设置页用以下标记说明服务需要怎样的凭据：

- **无需密钥**：Easydict 不要求填写 API Key；部分服务仍需网络、系统组件或本地程序。
- **项目内置**：使用项目提供的内置访问方式，无需用户填写密钥。上游限制变化时可能暂时不可用。
- **用户密钥**：需要在服务设置中填写自己的 API Key、App ID 或 Secret。
- **CLI**：需要先安装并登录相应的命令行工具。

> [!NOTE]
> 新安装的查询窗口默认启用有道词典、DeepL 和内置 AI。你可以在“设置 → 服务”中添加、移除、启用、
> 停用和排序服务。`CustomOpenAI` 支持添加多个实例。

## HTTP 翻译授权

开启 HTTP 服务器后，进入「设置 → 服务 → HTTP」。新安装的列表为空。点「＋」选择一个或多个服务，确认添加后再打开对应开关。关闭开关会保留列表项，点「−」会移除所选服务并撤销授权。重新添加时默认关闭。

从旧版升级时，原有服务器开关和旧版授权都不会自动添加服务。之前自动授权且尚未确认的服务会从列表移除。手动添加的服务保留原开关状态。只有窗口开关控制该窗口的查询，HTTP 也可单独使用未加入窗口的 Codex（`CodexCLI`）等服务。

要通过 HTTP 查询本地词典，请先[导入并启用 MDict 词典](./How-to-use-MDict-in-Easydict.md)，再在 HTTP 列表中添加并开启 MDict。向 `POST /translate` 发送 `serviceType: "MDict"` 和 `queryType: 2`，从 `translatedText` 读取词条正文。接口不返回词典标题或原始 HTML。未查到词条或只有图片等无法提取文字的内容时返回 `400`。MDict 不支持 SSE。

同一实例共享账号和模型。选择「CLI 默认模型」会使用 CLI 的配置。新请求使用监听端口所属实例的当前设置，客户端缓存的字幕不会自动重译。授权后若翻译失败，请检查登录状态或验证密钥。

在窗口页创建自定义服务。基础项 `CustomOpenAI` 和各个 `CustomOpenAI#实例ID` 单独授权。同名时按后缀区分，改名不改变标识。从最后一个窗口移除实例会撤销其授权，旧标识会返回 HTTP 400。请重新复制有效标识。[请求示例与错误排查](./GUIDE.md#本地-http-翻译接口)

## 词典

| 服务 | 使用条件 | 说明 |
| --- | --- | --- |
| Apple Dictionary | 无需密钥 | 查询 macOS“词典”App 中已启用的词典。 |
| MDict | 无需密钥 | 直接查询用户导入的 MDX/MDD 词典。 |
| 有道词典 | 无需密钥 | 在线查词和朗读，可单独用于英语单词发音。 |

在「设置 → 翻译 → 语音朗读」中选择默认和备用服务。内置的米粒 TTS（mili-tts）支持离线朗读普通话、美式英语和中英混合文本，无需在查询窗口添加。

## AI 翻译

| 服务 | 使用条件 | 配置 |
| --- | --- | --- |
| 内置 AI | 项目内置 | 默认启用，可直接查询。 |
| OpenAI、DeepSeek、Groq、智谱 AI、MiniMax、腾讯 TokenHub、Gemini、Claude、百度千帆 | 用户密钥 | 填写对应平台的 API Key，选择账号可用的模型。百度千帆使用 Chat V2 API。 |
| 自定义 OpenAI | 用户密钥 | 填写兼容 OpenAI 的接口地址和密钥，可添加多个配置。 |
| Ollama | 无需密钥 | 连接本机运行的 Ollama，或填写其他服务器地址。 |

### 用本机 Ollama 单独润色

要同时保留翻译和润色，保留原来的 Ollama 服务，在“设置 → 服务”中另加一个“自定义 OpenAI”，命名为“Ollama 润色”。

1. 接口地址填 `http://localhost:11434/v1/chat/completions`，模型填本机已安装的完整名称，例如 `llama3.2:latest`。本机默认 Ollama 无需鉴权，密钥栏填占位值 `ollama`，无需填写真实密钥。
2. 启用自定义提示词，用户提示词留空，Easydict 会直接发送查询原文。以英文润色为例，系统提示词可填 `Rewrite the text in its original language for clarity and fluency. Preserve its meaning. Return only the revised text.`
3. 在需要的窗口启用润色服务。只想润色时，可在该窗口停用其他服务。

## CLI

如果你已在终端登录以下命令行工具，可以直接使用对应账号翻译，无需另填 API Key。

| 服务 | 在终端中准备 |
| --- | --- |
| Claude Code | 安装 Claude Code 后运行 `claude` 并登录。 |
| Codex | 安装 Codex CLI 后运行 `codex login`。 |
| GitHub Copilot | 安装支持 ACP 的版本（如 `brew install --cask copilot-cli`），运行 `copilot login`。 |
| Antigravity | 安装支持 ACP 的 `agy`，运行 `agy` 或 `agy acp --login`。 |

1. 打开“设置 → 服务”，添加对应服务。
2. 确认检测到的命令行工具路径，点击“验证”。
3. 按需刷新模型列表，选择模型和可用的推理等级。

GitHub Copilot 和 Antigravity 的翻译会话与日常对话隔离，不写入这两个工具的对话历史。

## AI 工具

| 服务 | 使用条件 | 说明 |
| --- | --- | --- |
| 润色 | 项目内置 | 对输入文本进行 AI 润色。 |
| 总结 | 项目内置 | 对输入文本进行 AI 总结。 |
| 这是什么 | 项目内置 | 使用首选语言解释不熟悉的文本。 |

## 通用翻译

| 服务 | 使用条件 | 说明 |
| --- | --- | --- |
| DeepL、Google 翻译、Bing 翻译 | 无需密钥 | 联网即可使用。 |
| Apple 翻译 | 无需密钥 | macOS 15 及以上可开启离线翻译。未开启或使用 macOS 14 时，需[安装快捷指令](./How-to-use-macOS-system-translation-in-Easydict.md)。 |
| 百度翻译、火山翻译、阿里翻译、豆包翻译 | 用户密钥 | 填写对应翻译平台的凭据。 |
| 小牛翻译、彩云小译 | 项目内置 | 无需自行申请密钥。 |

### 豆包翻译

使用有权访问翻译模型的[火山方舟 API Key](https://console.volcengine.com/ark/region:ark+cn-beijing/apiKey)。模型栏填写模型 ID，默认值为 `doubao-seed-translation-250915`。Easydict 会自动请求 `https://ark.cn-beijing.volces.com/api/v3/responses`，无需填写网址。

遇到 HTTP 400 时，先核对模型 ID 和翻译语言对。若状态码下方显示了 `InvalidParameter` 等错误码，可查阅[方舟错误码说明](https://docs.volcengine.com/docs/ark/error-codes?lang=zh)。反馈时请提供错误码、模型 ID 和语言对，勿附上密钥或翻译原文。

## 配置建议

1. 先保留少量常用服务，避免一次查询产生过多网络请求。
2. 需要隐私或离线能力时，优先考虑 Apple Dictionary、MDict、Apple 离线翻译或本机运行的 Ollama，并停用同时查询的在线服务。
3. 使用 AI 服务时检查目标语言、模型和提示词设置；不同服务的语言覆盖并不完全一致。
4. 查询失败时先确认服务已启用，再检查凭据、CLI 登录状态、本地服务地址和网络连接。
5. API 价格、免费额度、模型名称和地区限制请以上游服务的当前说明为准。

## 相关文档

- [完整使用指南](./GUIDE.md)
- [在 Easydict 中使用 Apple Dictionary](./How-to-use-macOS-system-dictionary-in-Easydict.md)
- [在 Easydict 中使用 MDict](./How-to-use-MDict-in-Easydict.md)
- [在 Easydict 中使用 Apple 翻译](./How-to-use-macOS-system-translation-in-Easydict.md)
