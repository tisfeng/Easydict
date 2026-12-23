## 2026-12-23 | 任务：整理源码目录和功能归属

- **Links:** `20e5e261a`、`07704a433`、`5d05b73bb`、`ef93647ac`、`d52c897a6`
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3`

### 目标

缩短源码导航路径，集中维护同一功能的小型辅助类型，保留配置、服务协议和界面行为。

### 关键决策与变更

- 从 `af038912a` 开始，生产 Swift 文件从 378 个减到 355 个，直接包含这些文件的目录从 115 个减到 91 个。
- 查询历史和收藏由应用、查询会话和设置共同使用，移入 QueryRecords。设置目录只保留界面和展示选项。
- 服务基类与工厂归入 Core，跨提供商流式处理归入 Streaming。HTTP 请求适配仍归属 HTTPServer。
- 区分检测调度、OCR 翻译请求和 Apple 识别实现，保留共享 OCRResult。
- QueryWindowManager 调用 Screenshot.startCapture。预览和选区都使用 NSScreen.takeScreenshot，通过 CGDisplayCreateImage 获取图像。
- 删除无调用方的 Screencapture 命令行封装。保留当前七个截图源文件的内容、截图权限判断和选区处理。

### 验证

- 逐阶段检查 Xcode 文件引用、编译源清单和测试目标。最终 Debug 构建无项目警告，静态预检通过。
- Default 计划串行运行 54 个套件，198 项测试全部通过。
- 额外使用 10 个本地 JSON 样本验证六家服务的响应解码，未调用外部服务。
- 截图路径通过调用链和源码比对核查，诊断截图留存测试通过。未手动执行屏幕选区操作。
