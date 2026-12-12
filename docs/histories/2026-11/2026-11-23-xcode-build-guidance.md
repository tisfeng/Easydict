## 2026-11-23 | 任务：更正源码构建的 Xcode 要求

- **Links:** [PR #1274](https://github.com/tisfeng/Easydict/pull/1274) · [PR #1417](https://github.com/tisfeng/Easydict/pull/1417) ·
  [Apple 的 Xcode 27 发布说明](https://developer.apple.com/documentation/Xcode-Release-Notes/xcode-27-release-notes)
- **Context:** `Codex / GPT-6 / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

更正中英文开发者构建指南、中英文翻译指南和贡献指南中的 Xcode 版本，改为推荐 Xcode 27 并注明其运行环境，
确保五份指南的构建说明一致。

### 关键决策与变更

- Xcode 26.6 的 CI 构建在 `actool` 编译 Easydict target 仍引用的图标资源时失败。
  `dev` 的计划构建使用 Xcode 27.1 成功。
- [PR #1443](https://github.com/tisfeng/Easydict/pull/1443) 的记录显示，Xcode 26.1.1 可以构建并运行测试；维护者也未给出最低版本，
  因此指南只推荐 Xcode 27，并注明已知失败的 Xcode 26.6。
- 中英文开发者构建章节和贡献指南“开始开发”章节统一说明：构建当前源码需要 CocoaPods，推荐使用
  Xcode 27（需搭载 Apple 芯片且运行 macOS Tahoe 26.6 或更高版本的 Mac），Xcode 26.6 会在 `actool` 失败。
- 中英文翻译指南的安装步骤均推荐 Xcode 27，并继续链接到对应语言的开发者构建指南。
- 应用的最低部署版本为 macOS 13.0。

### 验证

- 静态核对五份指南与 CI 工具链，旧指南检查失败，更新后通过。
  中英文开发者构建指南与贡献指南的 Xcode 推荐措辞检查通过。
- Markdown 格式、相对链接、锚点和 `git diff --check` 检查通过。
- 本地未运行应用构建或测试。
