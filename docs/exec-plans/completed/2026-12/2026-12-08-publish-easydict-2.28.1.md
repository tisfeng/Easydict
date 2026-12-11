# 正式发布 Easydict 2.28.1 稳定版

- 状态：completed
- 创建日期：2026-12-08
- 负责人：Codex
- 关联 Issue/PR：[Codex #1230](https://github.com/tisfeng/Easydict/issues/1230)、[截图翻译 #1440](https://github.com/tisfeng/Easydict/issues/1440)、[DeepL #1441](https://github.com/tisfeng/Easydict/pull/1441)

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

2.28.1 稳定版 build 72 的草稿 472759003 已通过验收，用户授权正式发布。

## 目标与范围

- 目标结果：公开冻结的 2.28.1 稳定版并完成发布后跟进。
- 允许修改路径：发布流程的公开引用与 appcast，以及本计划及 history。
- 同任务 history：`docs/histories/2026-12/2026-12-08-publish-easydict-2.28.1.md`。
- 用户限制：使用现有草稿及已验收安装包。
- 非目标：重建或改写安装包。
- 验收标准：GitHub 最新稳定版、匿名下载、Sparkle 稳定渠道、Issue 跟进和清理均可复核。

## 工作计划

1. 核对草稿、认证、附件和冻结引用。
2. 执行稳定版 publish，验证匿名下载与 Sparkle。
3. 完成并复核 Issue/PR 跟进和本地收尾，归档记录。

## 风险与决策

- 发布执行计划暂存在忽略目录，确保发布检查时主工作树干净。
- 直接访问 GitHub Raw 检查公开更新源，遇到边缘缓存延迟时恢复原运行。

## 进度

- [x] 核对草稿身份、文件认证与冻结产物。
- [x] 完成公开发布及远程验收。
- [x] 完成 Issue/PR 跟进与本地收尾。

## 验证

- 2.28.1 为稳定渠道 Draft，三个 GitHub 附件的摘要与草稿验收记录一致，ZIP 和 DMG 本地校验通过。

- GitHub 最新稳定 Release 为 2.28.1。匿名下载的完整 ZIP 和 DMG 与冻结 SHA-256 一致。
- 公开 Sparkle 条目为 2.28.1 build 72 stable，双语描述与版本相符，ZIP 通过 2.27.0 内置公钥的 Ed25519 验签。
- #1230 和 #1440 在版本通知成功后标为已完成，#1441 收到版本通知。远程与本地临时发布分支和本版归档已清理。
- 发布预检发现草稿冻结后新增的本地验收记录。该提交先单独保留，发布后原样恢复到本地 dev。原运行 `publish-20261208T021116Z-5f81da32` 最终完成。

## 完成条件

- 发布工作流和跟进完成记录通过复核，计划与 history 已归档。
