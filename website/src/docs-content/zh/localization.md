---
title: "参与 Easydict 本地化"
---

Easydict 使用 Xcode 的 String Catalog 管理界面文案。请先按照[贡献指南](/zh/docs/contributing/#开始开发)准备开发环境，基于 `dev` 分支构建并运行项目。

## 添加语言

1. 在 Xcode 中打开 `Easydict/App/Localizable.xcstrings`，点击 `+` 添加语言。如果找不到目标语言，请在菜单底部选择 `More Languages`。
2. 翻译界面文案，然后在 `Easydict/App/InfoPlist.xcstrings` 中添加相同语言，翻译应用元数据和权限说明。

## 预览翻译

1. 点击 Xcode 顶部工具栏中的 Easydict，选择 `Edit Scheme…`。
2. 打开 `Run → Options`，在 `App Language` 中选择目标语言。
3. 关闭设置窗口，按 `⌘R` 运行 Easydict，检查翻译效果。

## 提交翻译

将更改推送到 GitHub，向 `dev` 分支[发起拉取请求](https://docs.github.com/zh/pull-requests)。

## 其他资源

- [Localization - Apple Developer](https://developer.apple.com/documentation/Xcode/localization)
- [Localizing and varying text with a string catalog - Apple Developer](https://developer.apple.com/documentation/xcode/localizing-and-varying-text-with-a-string-catalog)
- [Discover String Catalogs - WWDC23 Videos](https://developer.apple.com/videos/play/wwdc2023/10155)
- [Apple 本地化术语表](https://applelocalization.com)
- [Easydict 本地化示例 PR](https://github.com/tisfeng/Easydict/pull/668)
