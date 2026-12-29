## 2026-09-25 | 任务：定位 macOS 27 上 CodeQL 跟踪构建的三处启动失败

- **Links:** [09-25 跟踪构建](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-25-codeql-swiftpm-manifest-sandbox.md)
- **Context:** `Mavis / deepseek-flash / macOS 27.0 / Xcode 27.0 (27A266a)`

### 目标

同一工程在本机能编译，但 CodeQL 跟踪的 Swift 构建在解析依赖时就报 Bad CPU type in executable。

### 关键决策与变更

- 失败进程返回 EBADARCH（86）。用 `lipo -info` 检查时，sandbox-exec 和 tiffutil 仅含 arm64e 系列切片，带 x86_64 切片的其他工具可运行。
- SwiftPM 解析清单和宏插件服务启动分别调用 sandbox-exec。只处理前者会使失败移到 swift-frontend。
- 图标打包还会调用 tiffutil 合并多分辨率图片。关闭合并后 Xcode 直接复制各倍率资源。
- 仅在 [CodeQL 构建](../../../.github/workflows/codeql.yml) 使用 `-IDEPackageSupportDisableManifestSandbox=1`、Swift 的 `-disable-sandbox` 和 `COMBINE_HIDPI_IMAGES=NO`。不要推广到日常或发布构建。

### 验证

对比[失败运行](https://github.com/tisfeng/Easydict/actions/runs/36018866459)与[手动验证](https://github.com/tisfeng/Easydict/actions/runs/36048711146)，后者完成 Swift 分析。
更新 runner 或 tracer 后，逐项撤销参数并在跟踪环境重跑，分别检查解析、宏加载和资源阶段。
