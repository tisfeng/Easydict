## 2026-12-08 | 任务：发布 Easydict 2.28.1 稳定版

**Links:** [2.28.1 发布页](https://github.com/tisfeng/Easydict/releases/tag/2.28.1) · [执行计划](../../exec-plans/completed/2026-12/2026-12-08-publish-easydict-2.28.1.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

正式发布已准备好的 2.28.1 稳定版草稿。

### 变更

- 公开 GitHub 草稿 472759003，沿用 build 72、双语发布说明与已公证安装包。
- 将冻结的 appcast 提交 `fd68e3cbdfc2a48460bd5da5e92510be85caa4b1` 发布到 `dev`、`main`，版本 Tag 仍指向 `0bd3cd84118cb4c90ee2f0daccdd930d7b5b542c`。
- 通知并关闭 [#1230](https://github.com/tisfeng/Easydict/issues/1230#issuecomment-7503136576) 和 [#1440](https://github.com/tisfeng/Easydict/issues/1440#issuecomment-7503143621)，向 [PR #1441](https://github.com/tisfeng/Easydict/pull/1441#issuecomment-7503150344) 发送版本通知。

### 设计意图

以冻结草稿作为正式版来源。预检发现草稿验收记录是冻结之后新增的本地提交，先保留该提交再恢复原发布运行，发布后将记录原样恢复到本地 dev。

### 验证

- 发布运行 `publish-20261208T021116Z-5f81da32` 完成。GitHub 记载的公开时间是 12 月 8 日 10:13:06（北京时间），最新稳定版为 2.28.1。
- 匿名完整下载 ZIP、DMG 和校验文件，全部 SHA-256 与冻结草稿一致。
- 公开 [Sparkle feed](https://raw.githubusercontent.com/tisfeng/Easydict/main/appcast.xml) 的最新稳定条目为 2.28.1 build 72，含三项本地化描述。使用 2.27.0 配置内置的公钥验签成功。
- 两条 Issue 关闭状态为已完成，三条版本通知已复核。临时发布分支和本版归档已清理，跨版本缓存仍存在。
- 本地最终代码树通过零项目警告构建与严格预检。

### 受影响文件

- `appcast.xml`
- `changelog/2.28.1.md`
- `docs/exec-plans/completed/2026-12/2026-12-08-publish-easydict-2.28.1.md`
- `docs/histories/2026-12/2026-12-08-publish-easydict-2.28.1.md`

### 后续事项

- None
