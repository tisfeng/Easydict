## 2026-11-02 | 任务：二维码检测的调度、取消与结果合并

- **Links:** [09-29 二维码调度](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-29-port-qr-detection-completion.md)、
  [11-02 二维码迁移](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-02-modern-qr-detection.md)
- **Context:** `Codex / GPT-6 / macOS 27.0.1 / Xcode 27.2 (27B48)`

### 目标

保证检测完成后才交付结果，并区分主动取消和普通识别失败。

### 关键决策与变更

- 早期同步 Vision 接口把请求创建、执行和读取放到同一后台工作项，避免完成回调先于执行返回。
- 11 月在 macOS 15 及以上改用 DetectBarcodesRequest，较旧系统继续使用同步接口。两条路径都只检测一次。
- 取消向上传播。文本识别失败时仍允许返回已识别的二维码，避免把部分成功丢弃。

### 验证

迁移前后二维码 4 项和超时 5 项均通过。3 项 OCR 快照失败与[语言降级对照](2026-11-02-ocr-accurate-retry.md)一致。
