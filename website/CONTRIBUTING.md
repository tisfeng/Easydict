# Contributing to easydict.app / 参与官网开发

Report website bugs here with a URL, language, browser, viewport and reproduction steps. File macOS app issues in [Easydict](https://github.com/tisfeng/Easydict/issues). Remove personal data from screenshots.

官网问题请在本仓库提交，附链接、语言、浏览器、窗口尺寸和复现步骤。客户端问题请到 [Easydict](https://github.com/tisfeng/Easydict/issues)。截图请先移除个人信息。

External website PRs also require an [invitation](src/docs-content/en/contributing.md#pr-invitations). Discuss the change in an issue and wait for a maintainer’s invitation and bot confirmation before starting.

官网的外部 PR 也适用 [PR 邀请制](../CONTRIBUTING.md#pr-邀请制)。请先在 Issue 中讨论改动，等维护者明确邀请并收到 Bot 确认后再动手。

1. Fork the repository, branch from current dev and follow the [development guide](README.md). Keep a PR focused on one change.
2. Edit shared layouts in src/components, localized text in src/content.ts and demos in src/demos.ts. Check both languages, keyboard access, themes and reduced motion for UI changes. Only submit assets you may redistribute and document attribution.
3. Run all checks, attach relevant screenshots and open a PR against dev. Resolve discussions and wait for Website CI. Contributors need no Cloudflare access. Maintainers should review dependency, workflow and Worker changes before merging because main deploys automatically.

1. Fork 仓库，从最新 dev 新建分支，参照[开发指南](README_ZH.md)。每个 PR 聚焦一个目标。
2. 共享布局位于 src/components，双语文案在 src/content.ts，演示在 src/demos.ts。界面改动检查双语、键盘操作、明暗主题及减少动态效果。只提交有权分发的素材并注明出处。
3. 运行全部检查，附相关截图，向 dev 提交 PR。解决讨论并等待 Website CI。贡献者无需 Cloudflare 权限。main 会自动部署，维护者合并前请检查依赖、工作流和 Worker 变动。
