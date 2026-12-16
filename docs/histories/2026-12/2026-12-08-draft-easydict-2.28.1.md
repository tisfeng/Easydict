## 2026-12-08 | 任务：准备 Easydict 2.28.1 稳定版草稿

**Links:** [GitHub Draft](https://github.com/tisfeng/Easydict/releases/tag/untagged-a28984f742d0ddfed083) · [执行计划](../../exec-plans/completed/2026-12/2026-12-08-draft-easydict-2.28.1.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

准备 2.28.1 正式版的 GitHub 草稿，交由用户审阅。

### 变更

- 编写双语更新日志，突出 DeepL 网页翻译 HTTP 429 修复，收录 Codex 旧设置迁移与截图翻译窗口修复。
- 创建稳定渠道的 Draft `2.28.1`，构建号为 72，资产为 ZIP、DMG 和 SHA-256 校验文件。版本 Tag 指向 `0bd3cd84118cb4c90ee2f0daccdd930d7b5b542c`，临时同步分支指向 `fd68e3cbdfc2a48460bd5da5e92510be85caa4b1`。

### 设计意图

双语日志供 GitHub 和 Sparkle 共同使用。以 2.28.0 beta 为增量基线，并给从 2.27.0 升级的用户提供上一版更新说明入口。各阶段通过保留的本地状态恢复，用户可以审阅已经过公证和校验的草稿。

### 验证

- `build-for-testing` 的项目警告为 0，严格静态预检通过。17 项定向测试通过，包括真实 DeepL 翻译。54 项发布工具测试通过。
- 发布运行 `draft-20261207T183156Z-beb90e85` 成功。归档成功阶段耗时 732.31 秒，CAS 命中 0/3597。Sentry 调试符号上传成功。
- App 和 DMG 均通过公证、签名和票据验证。候选 appcast 包含稳定版 build 72 及 `en`、`zh-Hans`、`zh-Hant` 三项描述。
- GitHub Draft 标题、双语正文、三个附件的大小及 SHA-256、版本 Tag 与临时同步分支逐项复核通过。远程 `dev`、`main` 保持原提交，2.27.0 仍为公开最新稳定版。
- 从归档锁等待超时、公证脚本遗漏 `tempfile` 导入、代理中断 GitHub 资产上传三处恢复了原运行。公证使用单次导入补正并保留产物及验证流程，上传直连补齐缺失附件。

### 受影响文件

- `changelog/2.28.1.md`
- `docs/exec-plans/completed/2026-12/2026-12-08-draft-easydict-2.28.1.md`
- `docs/histories/2026-12/2026-12-08-draft-easydict-2.28.1.md`

### 后续事项

- 等待用户审阅。归档、候选 appcast 和运行状态保留在 `.tmp/release/2.28.1/`。
- 公证模块的 `tempfile` 源码导入仍须修复。本轮的截图窗口覆盖限于定向测试与已有 PR 验证记录。
