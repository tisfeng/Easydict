# Easydict 完整使用指南

Easydict 是一款 macOS 词典和翻译应用，支持输入翻译、鼠标划词、快捷键划词、OCR、朗读、
本地词典和多个在线/AI 服务。

## 功能概览

- 自动识别输入语言，并提供 52 种可选翻译语言；实际可用范围因服务而异。
- 输入、鼠标划词、快捷键划词、截图翻译和静默截图 OCR。
- Apple Vision OCR，并可选用有道 OCR 作为失败回退。
- Apple、百度、Bing、Google 和有道 TTS。
- 20+ 词典、翻译、AI、本地模型和 CLI 服务，完整清单见[服务总览](./SERVICES.md)。
- 主窗口、悬浮窗口和迷你窗口可分别选择服务。
- 查询历史、收藏、导出和清理；AI 结果支持 Markdown 显示。

## 安装

最新版本支持 macOS 13.0 及以上。macOS 11/12 用户可以使用旧版
[2.7.2](https://github.com/tisfeng/Easydict/releases/tag/2.7.2)，但该版本不再包含最新功能。

### Homebrew 安装（推荐）

```bash
brew install --cask easydict
```

### 手动安装

从 [GitHub Releases](https://github.com/tisfeng/Easydict/releases) 下载最新版本。

### 开发者构建

当前源码需要 macOS 13+、Xcode 16+ 和 CocoaPods。

1. 克隆仓库并切换到 `dev` 分支。
2. 在仓库目录运行 `pod install`。
3. 使用 Xcode 打开 `Easydict.xcworkspace`，不要打开 `Easydict.xcodeproj`。
4. 选择 Easydict scheme，按 `Command + R` 构建运行。

经常调试取词或 OCR 时，建议使用自己的 Apple Development 证书，避免 ad-hoc 签名导致
macOS 在重新构建后重置权限。项目脚本可以生成被 Git 忽略的本地签名配置：

```bash
chmod +x scripts/setup-team.sh
./scripts/setup-team.sh
```

无法自动检测 Team ID 时，可运行 `./scripts/setup-team.sh ABC123DE45`。没有开发者证书时可用
`./scripts/setup-team.sh --adhoc`；移除本地配置可用 `./scripts/setup-team.sh --uninstall`。

## 基本使用

| 操作 | 默认快捷键 | 结果 |
| --- | --- | --- |
| 输入翻译 | `Option + A` | 打开输入窗口，输入文本后按 Return 查询。 |
| 鼠标划词 | 无 | 选中文本后显示查询图标，悬停或点击后查询。 |
| 快捷键划词 | `Option + D` | 查询当前选中的文本。 |
| 截图翻译 | `Option + S` | 截取区域，识别文字后翻译。 |
| 静默截图 OCR | `Option + Shift + S` | 截取区域并把识别文字复制到剪贴板。 |
| 显示迷你窗口 | `Option + F` | 打开迷你查询窗口。 |

还可以在“设置 → 快捷键”中为剪贴板翻译、截图 OCR、剪贴板 OCR、显示 OCR 窗口、翻译并
替换、润色并替换等操作设置全局快捷键。这些操作默认可能没有快捷键。

## 权限

macOS 会根据使用方式请求权限：

- **辅助功能**：读取其他应用中选中的文本，以及执行替换等操作。
- **屏幕录制**：截图翻译、截图 OCR。
- **自动化**：控制浏览器、快捷指令或其他应用时使用。

在“系统设置 → 隐私与安全性”中授权。如果更换签名、移动 App 或重新构建，macOS 可能把它
视为新应用，需要重新授权。

## 划词与输入

Easydict 会根据目标应用选择合适的取词方式。若某个应用无法读取选中文本：

1. 检查辅助功能权限。
2. 尝试用 `Command + C` 确认文本本身可以复制。
3. 改用输入窗口或剪贴板翻译。
4. 对图片、扫描 PDF 或不可选择内容使用 OCR。

可在通用设置中启用输入时自动查询、反向翻译等行为。自动识别不准确时，请手动选择源语言。

## OCR

Easydict 默认使用 Apple Vision OCR；如果启用有道 OCR 回退，系统识别失败时会尝试有道。
可用语言取决于 macOS 版本，较新的系统通常提供更多识别语言。

- **截图翻译**：OCR 后立即查询已启用的服务。
- **静默截图 OCR**：只识别并复制文字，不显示翻译结果。
- **截图/剪贴板 OCR 与 OCR 窗口**：可从菜单使用，或自行设置全局快捷键。

系统 OCR 也会提取二维码内容。图片同时包含文字和二维码时，二维码内容会追加在识别文本之后。

OCR 结果不理想时，缩小截图范围、提高文字与背景对比度，并在设置中选择正确的识别语言。

### OCR 服务

默认使用 Apple OCR。要在截图翻译、剪贴板图片翻译或静默截图 OCR 中使用 Codex 或 OpenAI，
请先在“设置 → 服务”配置支持图片的模型，再在“设置 → 高级 → OCR 设置”选择相应服务。
图片会发送给所选服务。Codex OCR 使用你本机的 Codex CLI（需选择支持图片的模型）。
公式以可编辑的 LaTeX 源码保留，翻译由当前窗口已启用的服务处理。带预览的截图 OCR 使用 Apple OCR。

## TTS 朗读

Easydict 支持 Apple、百度、Bing、Google 和有道 TTS，默认使用有道。可以在 TTS 设置中调整
服务和自动朗读行为，也可以关闭“英语单词优先使用有道”等偏好。

在线 TTS 受网络和上游接口影响；系统 TTS 的声音和语言由 macOS 已安装语音决定。

## 服务设置

新安装默认启用有道词典、DeepL 和内置 AI。打开“设置 → 服务”可以：

- 添加、移除、启用、停用和排序服务；
- 查看服务是无需密钥、项目内置、用户密钥还是 CLI 类型；
- 为需要凭据的服务填写 API Key、App ID 或 Secret；
- 为主窗口、悬浮窗口和迷你窗口分别选择服务；
- 添加多个自定义 OpenAI 兼容服务。

服务清单、访问条件和配置建议见[服务总览](./SERVICES.md)。专题配置：

- [Apple Dictionary](./How-to-use-macOS-system-dictionary-in-Easydict.md)
- [MDict](./How-to-use-MDict-in-Easydict.md)
- [Apple 翻译](./How-to-use-macOS-system-translation-in-Easydict.md)

### Codex 翻译

在“设置 → 服务”中添加 Codex 后，确认顶部状态行显示已检测到本机 `codex` CLI 路径。
Easydict 直接复用你本机已安装并登录的 Codex CLI，并通过 CLI 获取与缓存模型列表和推理等级，
由 Easydict 统一控制选项（默认使用当前模型的最低支持档位）。原通过应用内 ChatGPT 托管登录使用 Codex 的用户需改用本机安装并登录的 `codex` CLI。

手动点击服务设置右下角的“验证”时，会使用当前服务选择的模型和推理等级验证翻译。修改模型或
推理等级后建议重新验证。

### GitHub Copilot 翻译

GitHub Copilot 服务使用你本机安装的官方 `copilot` CLI，因此需要先完成安装和授权：

1. 通过 Homebrew 安装（`brew install --cask copilot-cli`），或使用官方其他安装方式（需使用支持 `--acp` 的版本）；
2. 默认在终端执行 `copilot login` 完成 GitHub 授权，或改用导出受支持的 GitHub token 环境变量；
3. 在“设置 → 服务”添加 GitHub Copilot，确认状态行显示已检测到 CLI 路径。

Easydict 将认证交给官方 CLI。默认情况下，`copilot login` 从系统钥匙串读取登录凭据；
由于每次请求都会使用仅包含账号标识的一次性配置目录，CLI 原有 `config.json` 中保存的
明文凭据不会被带入。此外，Easydict 也可以将应用环境或登录 Shell 中已导出的
`COPILOT_GITHUB_TOKEN`、`GH_TOKEN` 或 `GITHUB_TOKEN` 传给 CLI，并将从登录 Shell
读取的值在应用运行期间缓存在内存中。使用权限和额度取决于你的 Copilot 订阅方案。

翻译默认复用按需启动的隔离 `copilot --acp --stdio` 持久化会话（仅传递一次性翻译文本，不保留跨次对话上下文）。为降低误操作风险，Easydict 会以隔离参数运行它：不提供任何工具、关闭内置 MCP、不加载工作目录的自定义指令、不使用远程控制，并关闭 CLI 自动更新。运行使用仅含账号标识的隔离临时配置目录，翻译内容不会留在 `~/.copilot` 下的会话记录中，进程退出后自动清理临时目录。

在服务设置中点击刷新按钮，获取并保存可用模型及推理等级。任一查询窗口启用 CLI 服务时，Easydict 也会在启动约 5 秒后检查一次缓存，此后在应用运行期间每小时检查一次；若尚无缓存或缓存已超过 24 小时，则后台刷新目录。设置页和查询窗口直接使用本地列表，重启后仍保留；打开菜单或开始翻译不会刷新目录。更新 CLI 或切换账号后，可手动立即刷新。刷新失败保留旧列表，等待下一次定时或手动刷新。退出应用时停止定时器，下次启动重新安排。

选择“CLI 默认模型”会沿用 CLI 当前本地配置或账号默认模型；推理等级仅展示当前模型支持的档位（默认使用最低支持档位，并忽略外部环境变量或配置文件中继承的推理等级）。若模型或推理等级已不可用，请在设置中刷新列表。若提示未安装或未登录，请先完成上面的安装与登录步骤。

如果 CLI 在翻译过程中请求使用工具，Easydict 会立即中止该次请求并提示错误。这是隔离预期
的异常信号，通常意味着 CLI 行为已变更，请反馈该问题。

### Antigravity 翻译

Antigravity 服务使用你本机安装的官方 `agy` CLI，因此需要先完成安装和登录：

1. 安装支持 `acp --stdio` 的 Antigravity CLI（`agy`）；
2. 在终端运行 `agy` 或 `agy acp --login` 完成登录（或按官方 CLI 文档配置 `GEMINI_API_KEY` / Google Cloud ADC）；
3. 在“设置 → 服务”添加 Antigravity，确认状态行显示已检测到 CLI 路径。

翻译复用按需启动的隔离 `agy acp --stdio` 持久化会话（仅传递一次性翻译文本，禁用默认自定义扩展与 MCP，并在临时空目录与沙盒模式下运行）。每次查询结束并关闭会话后，Easydict 会精准清理本次创建的临时会话记录，避免污染你本机的 Antigravity 对话历史。

模型列表和推理强度（`thought_level`）同样通过 ACP 动态获取并缓存；推理强度由 Easydict 统一控制并默认选择当前模型支持的最低档位。如果 CLI 在翻译过程中请求权限或调用工具，Easydict 会立即拒绝并中止本次请求。

## 查询记录与结果

- 在“设置 → 隐私”开启“本地自动保存”后，Easydict 会保存查询历史、最近 10 张截图（文件名带时间戳）和 OCR 原文日志。默认关闭，关闭后停止新增记录，已有文件和历史会保留。
- 收藏适合保存需要长期复习或引用的词条。
- AI 服务返回的 Markdown 会按富文本显示；复制时仍可获取文本内容。
- 服务卡片可以重试、复制或折叠，实际操作取决于当前窗口和服务状态。

## 应用内快捷键

这些快捷键只在 Easydict 窗口位于前台时生效：

| 快捷键 | 操作 |
| --- | --- |
| `Return` / `Shift + Return` | 查询 / 输入换行。 |
| `Command + K` | 清空输入。 |
| `Command + Shift + K` | 清空输入和结果。 |
| `Command + Shift + C` | 复制查询文本。 |
| `Command + Shift + J` | 复制第一个查询结果。 |
| `Command + I` | 聚焦输入框。 |
| `Command + S` | 朗读查询文本。 |
| `Command + R` | 重新查询。 |
| `Command + T` | 交换源语言和目标语言。 |
| `Command + P` | 固定或取消固定窗口。 |
| `Command + Y` | 隐藏窗口。 |
| `Command + 小键盘 +` / `Command + 小键盘 -` | 放大 / 缩小结果字号。 |
| `Command + Return` | 使用 Google 搜索输入文本。 |
| `Command + Shift + Return` | 使用欧路词典查询输入文本。 |
| `Command + Shift + D` | 使用 Apple Dictionary 查询输入文本。 |

全局快捷键可在“设置 → 快捷键”中修改。若组合键没有响应，检查是否与其他应用或系统快捷键
冲突。

## URL Scheme

使用下面的 URL 可以从其他应用发起查询，其中 `text` 必须进行 URL 编码：

```text
easydict://query?text=hello%20world
```

旧式 `easydict://文本` 形式在部分场景中可能失败，建议始终使用完整的 `query?text=` 格式。

### 配合 PopClip 使用

安装 [PopClip](https://www.popclip.app/) 后，可将下面的 AppleScript 动作安装为扩展：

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

## 故障排查

- **划词无效**：检查辅助功能权限，并确认目标应用允许选择或复制文本。
- **截图无效**：检查屏幕录制权限，授权后重新启动 Easydict。
- **只有某个服务失败**：检查该服务是否启用，以及凭据、CLI 登录、本地地址和网络状态。
- **语言不受支持**：切换服务；不同服务、OCR 和 TTS 的语言覆盖并不相同。
- **设置没有生效**：退出并重新打开 Easydict，再检查是否运行了多个版本。

## 参与贡献

- 开发流程和代码贡献见[贡献指南](../../../CONTRIBUTING.md)。
- 本地化贡献见[如何翻译 Easydict](./How-to-translate-Easydict.md)。
- 问题和建议请提交到 [GitHub Issues](https://github.com/tisfeng/Easydict/issues)。
