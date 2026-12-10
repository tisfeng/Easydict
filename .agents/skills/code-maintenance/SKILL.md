---
name: code-maintenance
description: 维护近期或指定范围内的代码和文档。默认只读检查并给出维护与重构建议及已证实的代码文档差异；明确要求修改时，在保留行为的前提下简化或重构代码、梳理文件与模块职责、退役废弃代码或整理 Markdown 结构。
---

<!--
Code simplification guidance adapted from:
https://github.com/getsentry/skills/blob/main/plugins/sentry-skills/skills/code-simplifier/SKILL.md
https://github.com/anthropics/claude-plugins-official/blob/main/plugins/code-simplifier/agents/code-simplifier.md
-->

# 代码与文档维护

先读项目规则。**默认仅只读检查并输出建议方案**；仅在用户明确要求修改时按指定范围执行，不顺手重排无关维度（如只改代码时不重排无关文档）。

## 确定范围

用户指定的文件、目录、提交范围、当前改动或全仓优先，保留用户已有改动。未指定时从 `HEAD` 选取近 7 天最多 50 个提交（无提交则报告无候选）：

```bash
git log HEAD --since-as-filter='7 days ago' --max-count=50 --format=%H
```

仅处理选中提交涉及的现行源码与文档，核对已删除路径引用；历史记录与已完成计划保持原貌。

## 简化与重构代码

仅做收益明确且可独立验证的改动；无明显收益时保持现状。

- **保行为简化**：先读调用方与测试，消除真实重复、过深嵌套与无意义转发，保留公开 API、序列化格式、错误处理、重试与取消等可观察行为。
- **职责归位**：拆分过长函数、过重类型或职责混杂文件；移动或拆分前核对构建目标、模块依赖和资源路径。
- **退役废弃代码**：确认无静态、动态、配置、兼容或工程引用后再删除；无法确认则保留并说明原因。
- **发现疑似缺陷**：不顺手改变可观察行为，报告证据交由单独修复或 `review`。

按技术栈加载对应指南：[Swift/Xcode](references/swift-xcode.md)、[Electron/TypeScript](references/electron-typescript.md)。

## 整理 Markdown 与核对文档

- **整理 Markdown**：按主题拆分过密段落、理顺列表层级并修复断链或排版问题；保持自然段落（除非项目另有行长约定），保留 frontmatter、表格、代码块与链接完整。
- **双向核对代码与文档**：对照候选代码与现行文档中的参数、默认值、路径和完整清单，只报告有代码或运行证据证实的不一致（既有差异交用户决定，本轮改码导致的过时直接同步）。

## 验证与交付

只读检查输出范围、建议方案（位置与收益）及已证实的文档差异；执行修改时按项目规则验证受影响入口，报告改动、验证结果（含未验证项）及文档差异处理状态。
