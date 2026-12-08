# 发布日志展示关键截图

- 状态：completed
- 创建日期：2026-12-08
- 负责人：Codex
- 关联 Issue/PR：[PR #1441](https://github.com/tisfeng/Easydict/pull/1441)

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

发布日志已有双语共享区块。2.28.1 的 DeepL 网页翻译修复有合入前后的实测截图，可复用修复后的结果。

## 目标与范围

- 目标结果：2.28.1 的 GitHub Release 与 Sparkle 更新说明均展示一张修复后截图，并在 Draft 内容规则中记录选图标准。
- 允许修改路径：`changelog/2.28.1.md`、`appcast.xml` 的目标描述、发布 Skill 的内容规则，以及本任务计划和历史。
- 同任务 history：`docs/histories/2026-12/2026-12-08-release-notes-screenshots.md`
- 用户限制：少量关键截图，复用 #1441 的修复后实测结果。
- 非目标：发布新版本、替换产物、改动其他版本、推送现有本地未发布提交。
- 验收标准：共享区块只引用一次截图，GitHub 正文及各语言 appcast 描述正确，发布 Tag 和资产保持原样。

## 工作计划

1. 核对 PR 图片、公开 Release 和当前发布分支。
2. 在独立检出整理 canonical notes 和 Draft 规则，预览后同步并复查两个发布渠道。
3. 验证 Sparkle 更新说明及项目交付门禁，记录结果。

## 风险与决策

- 采用公开 PR 附件的原始 HTTPS 地址，发布前检查可匿名加载。
- 本地 `dev` 含待集成的提交。独立检出以远程分支为基线，限制远程提交为本任务范围。

## 进度

- [x] 准备共享截图和 Draft 内容规则。
- [x] 同步并核对已发布日志。
- [x] 完成交付验证和归档。

## 验证

- 核对 GitHub 页面只渲染一张截图，Release 正文与 canonical Markdown 一致，`main` 与 `dev` 的 appcast 均包含对应更新。
- 独立 Sparkle 2.10.1 测试宿主从公开 feed 发现 2.28.1（构建 72），窗口中成功加载 DeepL 截图，检查未出现横向滚动。
- 对照原发布 Tag、Release ID、资产 ID 与摘要、Sparkle enclosure 及历史条目。
- 运行零项目警告的 `build-for-testing` 和严格静态预检。

## 完成条件

- 发布页面和 appcast 通过验证，流程规则已交付，验证证据及限制已记录。
