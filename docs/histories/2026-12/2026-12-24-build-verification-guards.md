## 2026-12-24 | 任务：跨工作树编译复用与漏跑检测

- **Links:** [12-24 首次实验](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-24-build-verification.md)、
  [12-24 并发计时](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-24-build-reuse-performance.md)、
  [12-24 漏跑检测](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-24-build-verification-guards.md)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3 (27C47)`

### 目标

相同输入可以复用可信编译记录，但实际运行测试、启动已签名应用和外部贡献验证有各自的前提。

### 关键决策与变更

- 按实际输入计算指纹，加进程锁合并并发编译。等待期间输入变化即拒绝原指纹。记录不可用时回到正常构建。
- 分别校验编译记录、测试包和本机 Debug 应用。无签名构建可能覆盖已签名产物，启动前仍需核实来源和签名。
- 请求混合有效与不存在的套件时，工具可能返回成功。对每个筛选项核对实际执行记录，包括参数化方法。

### 验证

| 本机对照场景 | 观察结果 |
| --- | --- |
| 新目录首次构建 | 272 秒，CAS 命中 48% |
| 同树三次验证命中 | 0.34、0.29、0.30 秒 |
| 新关联工作树命中 | 0.61 秒 |
| 双工作树并发 | 仅编译一次，分别为 53.95 和 53.77 秒 |
| 5 项测试，Scheme 与直接运行 | 18.03 秒对 5.75、6.51 秒，三份结果标识一致 |
| 混合有效和不存在的套件 | 原退出码 0，修复后指出漏跑并返回 1 |
| 共享锁忙且不等待 | 返回 75 |

各行为分阶段样本。额外限制 SwiftPM 更新的计时波动较大，未据此改动默认参数。
