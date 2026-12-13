## 2026-12-08 | 任务：同步 DeepL 修复截图与 Draft 选图规则

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-08-release-notes-screenshots.md)、[2.28.1 正式版](https://github.com/tisfeng/Easydict/releases/tag/2.28.1)、[PR #1441 实测截图](https://github.com/tisfeng/Easydict/pull/1441#screenshots)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按改进方案为 2.28.1 添加 DeepL 网页翻译的修复后截图，并将关键截图纳入 Draft 内容检查。

### 变更

- 在双语共享区块补一张 #1441 的修复后实测截图，配上中英文图注和替代文本。
- Draft 规则明确按用户可见影响选图，通常每版 0–2 张，验收 GitHub 与 Sparkle 显示。
- `sync-notes` 已同步 GitHub 正文及 `main`、`dev` appcast。两个远程分支随后同步 canonical Markdown 和 Draft 规则，提交 `80878ab44`。

### 设计意图

复用已有共享区块和公开附件，两个发布渠道从同一份 Markdown 获取截图。用独立检出同步发布，最后将远端结果合入本地 `dev`，保留既有三笔本地提交。说明文件推送由账户权限绕过 GitHub 的 PR 规则及 `dev` 的必需检查规则。

### 验证

- GitHub 正式版页面渲染一张截图，Release 正文与 canonical Markdown 一致。Tag、Release ID、原有三份资产及摘要均一致。
- 公开 appcast 的 `en`、`zh-Hans`、`zh-Hant` 描述各有一张截图，历史条目与签名 enclosure 保持一致。
- 独立测试宿主使用 Easydict 当前项目的 Sparkle 2.10.1 框架，从公开 feed 发现构建 72。截图在原生窗口中成功加载，图像宽 400 CSS 像素，内容区宽 558 CSS 像素，无横向滚动。未执行安装。
- `.agents/scripts/agent-xcodebuild.sh build-for-testing CODE_SIGNING_ALLOWED=NO`：通过，项目警告为 0。
- `.agents/scripts/agent-preflight.py --base origin/dev`：通过，包括严格 SwiftLint 检查。

### 受影响文件

- `changelog/2.28.1.md`
- `appcast.xml`
- `.agents/skills/release-easydict/references/release-workflow.md`

### 后续事项

None
