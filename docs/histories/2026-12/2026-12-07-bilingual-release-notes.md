## 2026-12-07 | 任务：GitHub 双语日志与 Sparkle 本地化

- **Links:** [12-07 双语日志](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-07-bilingual-release-notes.md)、
  [12-08 截图实测](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-08-release-notes-screenshots.md)
- **Context:** `Antigravity / Unknown / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

同一个版本要在 GitHub 展示两种语言，在应用内只显示匹配语言，同时兼容旧客户端。

### 关键决策与变更

- 从同一份 Markdown 生成 GitHub 正文和更新源。GitHub 先英文后中文，截图等共享内容只出现一次。
- 当时的本地化匹配无法仅靠裸 zh 覆盖目标环境。更新源分别写入 en、zh-Hans、zh-Hant，两种中文共用简体正文。
- 更新说明与更换安装包分开核对。正文同步后复查历史条目、签名附件及发布资产，不能仅检查网页。

### 验证

首轮 54 项发布测试通过。简繁中文环境显示中文日志，英语和日语环境显示英文日志。
2.28.1 的公开更新源三种描述各包含一张截图，GitHub 页面只显示一次。
使用项目的 Sparkle 2.10.1 在独立宿主查看 build 72，400 CSS 像素宽的图片在 558 像素内容区内无横向滚动。未执行安装。
