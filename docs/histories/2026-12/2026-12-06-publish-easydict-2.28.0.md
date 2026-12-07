## 2026-12-06 | 任务：发布 Easydict 2.28.0 beta

**Links:** [2.28.0 beta](https://github.com/tisfeng/Easydict/releases/tag/2.28.0)、[2.27.0 stable](https://github.com/tisfeng/Easydict/releases/tag/2.27.0)、[执行计划](../../exec-plans/completed/2026-12/2026-12-06-publish-easydict-2.28.0.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

正式发布现有 2.28.0 beta 草稿，验证 GitHub 下载和 Sparkle 更新，将 2.27.0 提升为稳定版，并完成相关 Issue 和 PR 的跟进。

### 变更

- 正式发布 GitHub 草稿 470420957，沿用 build 71、现有安装包和冻结的发布日志。发布 Tag 指向 `4173f8ab10f7a03a9bf078627644e22c95e11118`。
- 将冻结的 Sparkle appcast 提交 `f89c8f392ba5f85944e4fba6c420646a7cdf989b` 发布至 `main`，将开发历史集成至 `dev` 的 `468636735c3d926a8f66632da1797a32e4a18029`。GitHub 将 2.27.0 标为最新稳定版，Sparkle 将 build 70 提升至稳定渠道。
- 关闭并通知 #871、#1386、#1396，已关闭的 #1433 补发通知。向 PR #1335、#1403、#1407 各发一条版本通知。#1352 维持已关闭状态。

### 设计意图

沿用已签名、公证和验收的草稿产物。GitHub 的公开安装包、Sparkle feed 和两个渠道都通过验证后，才执行版本通知和临时分支清理。Issue 是否关闭取决于发布版中的改动是否覆盖原始报告。

### 验证

- `publish-20261205T180146Z-73f109f5` 在 2026-12-06 02:02:33（北京时间）公开 GitHub Release。匿名检查 ZIP 和 DMG 的响应头及 Range 请求，完整下载 ZIP、DMG 和 `SHA256SUMS.txt` 后校验成功。
- 公开 [Sparkle feed](https://raw.githubusercontent.com/tisfeng/Easydict/main/appcast.xml) 含 2.28.0 build 71 beta 和 2.27.0 build 70 stable。使用 2.27.0 的 Sparkle 公钥，对完整下载的 2.28.0 ZIP 验证 Ed25519 签名。2.27.0 ZIP 的 SHA-256 与公开校验文件一致，并通过 2.26.0 公钥验签。
- GitHub Raw 的旧缓存使首次远程 feed 验收超时。缓存刷新后恢复同一运行，完成远程 Git 引用、安装包和 feed 校验。
- GitHub 日志报告 `dev` 和 `main` 的直接推送绕过了 PR 与线性历史保护，`dev` 还绕过了两项必需状态检查。
- 逐项复查远程 Issue 状态及 7 条原始版本通知。发布流程删除本地与远程临时发布分支，清理该版本的生成目录。旧依赖预热目录移至忽略目录，保留跨版本构建缓存。

### 受影响文件

- `appcast.xml`
- `changelog/2.28.0.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-publish-easydict-2.28.0.md`
- `docs/histories/2026-12/2026-12-06-publish-easydict-2.28.0.md`

### 后续事项

- #654、#1177、#1194 继续开放。详见对应 Issue。
