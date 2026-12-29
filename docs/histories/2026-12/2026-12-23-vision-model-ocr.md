## 2026-12-23 | 任务：统一 OCR 服务名称并扩展图片输入

- **Links:** [12-23 图片能力](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-23-vision-model-ocr.md)
- **Context:** `Codex / GPT-6 / macOS 27.2 / Xcode 27.3`

### 目标

截图设置复用服务名称，按当前模型的图片能力提供 OCR，保留豆包翻译的专用协议。

### 关键决策与变更

- 区分服务是否实现 OCR 与当前模型能否接收图片。前者决定菜单成员，后者控制可选状态、单独识别和合并翻译。
  用户切换到纯文本模型时保留已存选择并提示换模型，避免静默改发到其他在线服务。
- Apple 固定在首位。说明按用途分两行，远程图片发送提示独立显示。服务 ID 与自定义实例名称保持不变。
- 兼容 Chat Completions 的服务共用图片内容块。DeepSeek 沿用专用请求，内置 AI 固定文本模型不开放。
  Claude Messages 和 Claude Code 使用独立的 MIME 类型与 Base64 数据。
- Copilot 和 Antigravity 在独立 ACP 会话中发送图片块，发送前检查握手返回的图片能力。
  旧 Antigravity 缓存将图片能力固定为否，因此新版单独缓存实际发现的能力。
- 继续使用现有 OCR 与翻译合并条件及解析器，保留自定义提示词、查词模式等独立查询路径。

### 验证

- Debug 定向测试 42 项通过，项目警告为零。设置窗口核实两行推荐文案、远程提示与菜单禁用状态。
  macOS 上 Picker 子项的 disabled 未实际生效，改用 Menu 与互斥 Toggle，并监听服务配置和 CLI 模型变更。
- 真实公式图片通过 Claude Code、GitHub Copilot、Antigravity、Codex 和 DeepSeek 识别。
  Codex 和 DeepSeek 同时验证合并请求及公式渲染。

### 后续

- Gemini 返回项目已暂停，MiniMax 鉴权失败。其余未完成实测的接口仍需在具备图片模型和有效配置的环境验证。
- 未声明图片能力的自定义模型允许尝试，服务端仍可能拒绝图片。
