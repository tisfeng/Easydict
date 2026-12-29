## 2026-11-02 | 任务：Vision OCR 冷启动与逐次降级

- **Links:** [PR #1382](https://github.com/tisfeng/Easydict/pull/1382)、
  [09-26 冷启动实验](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-26-ocr-cold-start-warmup.md)、
  [10-29 并发与降级](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-10/2026-10-29-vision-ocr-fallback.md)、
  [11-02 撤销预热](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-02-ocr-accurate-retry.md)
- **Context:** `Codex / GPT-6 / macOS 27.0.1 / Xcode 27.2 (27B48)`

### 目标

首次识别曾耗时 88–118 秒。日志里反复出现找不到有效 E5 的提示，热缓存上的重复测试无法暴露问题。

### 关键决策与变更

- 9 月观察到单个重模型在设备上编译约需 26–28 秒，尝试启动时延迟预热。二维码检测产生的缓存独立于文本识别。
- 10 月发现预热会与用户请求竞争，真实 accurate 请求最长达到 179 秒。超时切换 fast 也不能保证底层工作立即退出。
- 11 月撤掉启动预热及进程级永久降级。每次请求有界等待 accurate 执行槽，由底层操作退出时释放，防止超时后重复并发。
- 单次请求最多降级一次，取消继续向上传播。按语言等价关系匹配 fast 的支持列表，保留偏好顺序并使用 Vision 返回的标识。

### 验证

语言匹配探查中，严格比较只得到 0 项，改用等价判断后按偏好保留 6 种支持的语言。未覆盖旧系统真机及所有冷启动组合。
同签名前后各运行 12 项测试。超时 5 项、二维码 4 项均通过，3 项 OCR 快照测试前后均失败。
既有日文识别差异未解决。冷启动耗时来自不同阶段的现场记录，不能用热缓存结果推算首次延迟。
