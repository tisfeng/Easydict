# 准备 Easydict 2.28.1 稳定版草稿

- 状态：completed
- 创建日期：2026-12-08
- 负责人：Codex
- 关联 Issue/PR：[DeepL #1441](https://github.com/tisfeng/Easydict/pull/1441)、[Codex #1437](https://github.com/tisfeng/Easydict/pull/1437)、[截图翻译 #1445](https://github.com/tisfeng/Easydict/pull/1445)

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

2.28.0 beta 已发布，2.27.0 当前为稳定版。待发布源码恢复了遇到 HTTP 429 的 DeepL 网页翻译，迁移了旧 Codex 推理等级，并改善了屏幕边缘的截图翻译。

## 目标与范围

- 目标结果：创建 2.28.1 稳定渠道的已验证 GitHub Draft。
- 允许修改路径：`changelog/2.28.1.md`、本计划及对应 history，隔离发布目录内的版本元数据及候选 appcast。
- 同任务 history：`docs/histories/2026-12/2026-12-08-draft-easydict-2.28.1.md`。
- 用户限制：在 Draft 阶段停下，交由用户审阅。
- 非目标：公开 Release、推进公开更新源或处理 Issue。
- 验收标准：零项目警告构建及严格预检通过。正式签名和公证产物、双语说明、Tag 与临时发布分支均验证一致。

## 工作计划

1. 确认既有版本与发布源码，编写双语更新日志。
2. 运行构建与静态预检，通过后本地提交更新日志。
3. 执行稳定渠道 Draft 工作流，验收附件、候选 appcast 和冻结状态。
4. 归档验收记录并交付 Draft URL。

## 风险与决策

- 采用 2.28.0 作为增量日志基线，并为从上一稳定版升级的用户提供 2.28.0 beta 完整说明。
- 首标题突出影响翻译可用性的 DeepL HTTP 429 修复。
- 复用长期 Release 构建缓存和本机的非交互签名配置。

## 进度

- [x] 核对 GitHub Release 和源码范围。
- [x] 验证并提交更新日志。
- [x] 生成并验证 Draft，归档执行记录。

## 验证

- 发布基线 `2.28.0` 至 `7519851dc` 的变更已核对。

- Xcode 的项目警告为 0，严格静态预检通过。17 项定向测试和 54 项发布工具测试通过。
- App 与 DMG 的 Apple 公证、票据和签名验证通过。GitHub 的三个附件均通过大小与 SHA-256 校验。
- 稳定渠道候选 appcast 的 `en`、`zh-Hans`、`zh-Hant` 描述齐全。远程公开 `dev`、`main` 和最新稳定 Release 已核对。
- 归档阶段遇到锁等待超时，公证入口缺少 `tempfile` 导入，GitHub 附件上传遭代理断开。通过原运行恢复归档，使用仅对本次公证生效的 Python 导入补正，直连补传两个缺失附件。最终复核通过。

## 完成条件

- GitHub Draft 可供维护者审阅，签名、公证、资产哈希、更新源及 Git 引用验收完成。
