## 2026-11-13 | 任务：一次图片请求顺序输出 OCR 原文与译文

- **Links:** [PR #1403](https://github.com/tisfeng/Easydict/pull/1403)、[PR #1391](https://github.com/tisfeng/Easydict/pull/1391)、
  [11-09 公式渲染](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-09-shared-formula-rendering.md)、
  [11-11 DeepSeek 图片输入](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-11-deepseek-vision-ocr.md)、
  [11-11 流式排版](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-11-stream-ocr-source.md)、
  [11-13 联合请求](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-13-sequential-ocr-translation.md)
- **Context:** `Unknown / Unknown / macOS 27.0 / Xcode 27.2 (27B52)`

### 目标

减少相同模型重复处理图片的开销，同时让用户先看到原文并能及时复制、纠正或取消。

### 关键决策与变更

- 匹配图片和翻译配置时，用独立 JSON 字段依次传递原文和译文。增量解码必须处理分片内的转义和未闭合字段，最后再校验完整对象。
- 闭合公式可以提前排版，复制仍用源文。只做 OCR、关闭自动查询或选择其他服务时保留各自路径。
- 清空前保留已确认语言，未确认的旧检测结果重新计算。写回前检查图片、输入、配置、语言和请求代次。
- 后续按[模型图片能力](../2026-12/2026-12-23-vision-model-ocr.md)区分服务支持与模型可用性。

### 验证

定向 84 项、本机集成 14 项通过，含 Codex 和 DeepSeek、多服务、取消、替换及首段后粘贴。
此前公式渲染回归 185 项离线用例通过，在线扩测受 Copilot 环境限制。真实论文窗口观察到原文公式提前排版和译文逐步出现。
早期双字段校验曾失败，明确对象模板后复测通过。普通和联合请求都曾多识别一个分母平方，结构校验不能保证公式准确。
