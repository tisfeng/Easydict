## 2026-12-17 | 任务：统一使用 Xcode 工程构建 Easydict

- **Links:** 05d756f6a（移除 CocoaPods）
- **Context:** Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2

### 目标

移除只包含一个工程的顶层工作区，保留原有依赖版本和共享 scheme。

### 关键决策与变更

- 统一打开 `Easydict.xcodeproj`。内嵌的 `project.xcworkspace` 使用自引用，清除旧工程名称。
- 以 Git 跟踪的 SwiftPM 锁文件为准，原样迁入工程并纳入版本控制。此前本机被忽略的锁文件有 69 项依赖，与仓库的 67 项中有 45 项状态不同，不能用来替换仓库版本。
- 工程继续把同一份锁文件复制到应用资源，供致谢列表读取。BuildTools 保留独立的锁文件。
- 本地构建、CI、CodeQL 和发布归档改用工程入口，依赖预热、缓存指纹与发布预检读取工程内的锁文件。

### 验证

- 使用独立的 DerivedData 和 `-onlyUsePackageVersionsFromResolvedFile`，核对 SwiftPM 实际解析的 67 项依赖与迁移前完全一致。
- 两份工作流通过 actionlint，发布脚本 16 项测试通过。
- Debug 测试构建项目警告为 0。无签名 Release 归档包含 arm64 和 x86_64，两个产物的致谢资源均与原锁文件字节一致。Release 的 x86_64 链接有地址歧义警告。
- 默认并行运行曾出现 Vision 模型加载超时和任务超时断言失败。迁移前的产物也出现 OCR 失败，迁移后单独运行超时测试通过，关闭测试并行后完整通过 192 项测试。

### 后续

- 本地验证 Release 归档需显式传入 `EASYDICT_SKIP_SENTRY_UPLOAD=YES`。关闭签名仍会触发带源码的 Sentry 上传。首次尝试已中止，未能确认服务端接收情况，重跑日志确认已跳过。
