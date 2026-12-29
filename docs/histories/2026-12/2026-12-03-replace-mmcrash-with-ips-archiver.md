## 2026-12-03 | 任务：本地崩溃归档与 Sentry 上报分离

- **Links:** [Issue #1194](https://github.com/tisfeng/Easydict/issues/1194)、
  [11-29 事件采集](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-29-reduce-sentry-error-volume.md)、
  [12-03 崩溃归档](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-03-replace-mmcrash-with-ips-archiver.md)
- **Context:** `Antigravity / Gemini 4 Neon (High) / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

离线或用户关闭上报后，仍需在导出日志时取得系统崩溃报告。

### 关键决策与变更

- 此前减少自动上报的 HTTP 5xx，将卡死阈值调至 5 秒，同时保留崩溃采集。网络请求错误量与实际崩溃应分别衡量。
- 移除 MMCrash，启动时和延迟 20 秒在后台归档与当前 Bundle ID 匹配的系统 .ips，兼顾报告生成延迟及不同安装身份。
- 延续本地 Crash 日志目录。独立管理上报启停，不能从本地归档成功推断服务器已收到事件。

### 验证

11 月 Release 构建覆盖 arm64 和 x86_64。12 月检查移除旧处理器后的工程引用及归档路径，修复后 10 项归档测试通过。未在 Release 主动触发线上崩溃。
