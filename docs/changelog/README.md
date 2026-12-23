# Changelog

本目录保存 Easydict 各版本的 GitHub Release 正文，也是 Sparkle 应用内更新日志的唯一
Markdown 来源。

## 文件约定

- 文件名必须为 `<version>.md`，例如 `2.22.0.md`；版本使用 `x.y.z` 格式。
- 正文使用 UTF-8 和 LF 换行，不添加 YAML front matter 或 Release 标题。
- GitHub Release 名称为版本号，正文必须与对应 Markdown 一致。双语首标题按[发布技能的标题格式](../../.agents/skills/release-easydict/references/release-workflow.md#标题格式)选用同一类型和主题。
- 新版本使用单文件**中英文双语分区**（**先英文、后中文**），以成对 HTML 注释标记划分供 Sparkle 提取：

```markdown
<!-- release-notes:en:start -->
# ✨ feat: <concise English summary>
...
<!-- release-notes:en:end -->

---

<!-- release-notes:zh:start -->
# ✨ 新功能：<简洁中文摘要>
...
<!-- release-notes:zh:end -->

<!-- release-notes:shared:start -->
（可选：共用于中英文的截图或媒体附件，GitHub 仅显示一次，Sparkle 各语言版本均自动附加展示）
<!-- release-notes:shared:end -->
```

- 标记外只允许空行和水平分隔线（`---`），不得有其他正文；英文与中文区块内的 PR/commit 链接集合必须一一对应；`shared` 区块为可选，存在时必须排在中文区块之后且非空。
- 历史单语版本（如 `2.22.0`–`2.27.0`）仍按单 `<description>` 模式兼容；新版本发布 preflight 会校验双语区块完整存在。
- 可以在发布开始前直接编辑 Markdown；编辑后重新运行验证。发布状态冻结后发生的改动会
  触发哈希不一致，必须重新开始或明确重建 Draft，不能静默沿用旧 appcast。
- GitHub PR 和比较范围链接使用简短的 Markdown 标签，例如 `[#1285](https://github.com/tisfeng/Easydict/pull/1285)`；不要在新版本正文中直接显示完整裸 URL。

## 发布关系

```text
docs/changelog/<version>.md
├── GitHub Release body（完整双语 Markdown：先英文，--- 分隔，后中文）
└── Sparkle appcast description（按系统语言匹配）
    ├── <description xml:lang="en">      （英文 HTML；非中文系统默认回退）
    ├── <description xml:lang="zh-Hans"> （简体中文 HTML）
    └── <description xml:lang="zh-Hant"> （复用简体中文 HTML）
```

发布脚本会校验文件、固定其 SHA-256，并在 Draft、publish、resume 和远程验证阶段检查
内容没有漂移。正文比较只规范化 GitHub 的 CRLF/LF 和单个文件结尾换行，其他字符和空白
必须一致，并使用发布脚本内置的零依赖 Markdown 渲染器生成 HTML。

已发布版本如果需要修订，先修改并提交对应 Markdown；随后应在明确授权的维护任务中同步
GitHub Release 和 appcast。不要只手动修改其中一个发布表面，发布校验会把这种状态视为
内容漂移。
