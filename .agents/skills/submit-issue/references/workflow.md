# Easydict submit-issue 工作流契约

执行前阅读；[`submit_issue.py`](../scripts/submit_issue.py) 需 Python 3.10+ 解释器（参数详情见 `--help`）。

## 仓库解析与模板字段

- **目标仓库**：未传 `--repo` / `GH_REPO` 时，从当前 Git remote 解析唯一根仓库（在 Easydict 工作树中即 `tisfeng/Easydict`）；`plan` / `apply` 实时校验 `isArchived == false` 与 `hasIssuesEnabled == true`。
- **模板与类型**：仅支持 `bug` 与 `feature`（不支持 `dev`），按 `--kind` + `--lang`（`zh` / `en`，默认 `zh`）选择单语模板；脚本拒绝跨类型混传参数：

| 类型 (`--kind`) | 模板 | 默认标签 | 必填参数 | 选填参数 |
| --- | --- | --- | --- | --- |
| `bug` | [bug_zh.md](../assets/bug_zh.md) / [bug_en.md](../assets/bug_en.md) | `bug` | `--description`、`--reproducible`、`--steps`、`--expected`、`--app-version`、`--device` | `--logs`、`--solution`、`--reference`、`--willing-to-pr`、截图参数 |
| `feature` | [feature_zh.md](../assets/feature_zh.md) / [feature_en.md](../assets/feature_en.md) | `enhancement` | `--description`、`--use-case` | `--solution`、`--reference`、`--willing-to-pr`、截图参数 |

## 字段校验与规范

- **`--app-version`（`bug` 必填）**：须为非空单行，且包含具体版本号（如 `2.28.1`、`2.28.1-beta.1`）。拒绝 `latest`、`最新`、`最新版本`、`n/a`、`unknown` 等模糊值；请用户确认实际运行版本（菜单栏下拉第一行或「设置 -> 关于」查看），或仅在当前源码/Debug 实例实测时取已核实版本号。
- **`--reproducible`（`bug` 必填）**：规范化为 `可重现` / `不可重现`（`zh`）或 `Reproducible` / `Non-reproducible`（`en`），允许在此前缀后附带括号或冒号说明（如 `可重现（撤销权限后 100% 复现）`）。
- **`--device`（`bug` 必填）**：设备型号与 macOS 版本（如 `Apple M1 Pro, macOS 14.0`）。
- **`--logs`（`bug` 选填）**：Easydict 日志位于 `~/Library/Application Support/com.izual.Easydict/logs/app`（菜单栏图标 -> 帮助 -> 导出日志）；写入正文前务必脱敏并只贴关键片段。
- **`--willing-to-pr`**：默认不勾选（`- [ ]`）；仅在用户明确表示愿意提交 PR 时传 `--willing-to-pr`。
- **`--reference`**：支持 `#123`、`owner/repo#123`、GitHub Issue/PR URL 或 HTTPS 链接（可附单行说明，可重复）；非空时才在正文末尾附加关联上下文区块。
- **未填选填项**：统一渲染为 `_No response_`，与 GitHub Issue Form 行为一致。

## 语言、标题与脱敏

- **语言**：1) 用户明确偏好；2) 当前对话主要语言（默认 `zh`）。仓库已启用 [issue-translator.yml](../../../../.github/workflows/issue-translator.yml) 自动互译，使用单语模板即可。
- **标题规范**：非空单行（`<= 256` 字符），与正文自然语言一致；推荐前缀：
  - `bug`：`🐞 反馈问题：<标题>`（`zh`） / `🐞 Bug Report: <title>`（`en`）
  - `feature`：`🚀 功能建议：<标题>`（`zh`） / `🚀 Feature Request: <title>`（`en`）
- **脱敏要求**：提交前移除 API Key、Token、Cookie、Authorization 头、密码及含本机用户名的绝对路径（改写为 `~/...`）。

## 标签、查重与幂等验证

- **标签**：显式 `--label` 按仓库标签大小写不敏感匹配并规范化，未知标签报错停止；未传 `--label` 且未传 `--no-default-label` 时应用默认标签（`bug` / `enhancement`）。
- **查重与幂等**：`plan` 只读查询 `potential_duplicates`（含 `open` 与 `closed`，可用 `--search-query` 覆盖）；`apply` 仅在恰有 1 条精确同标题开放 Issue 且 `title`/`labels`/`body` 与计划一致时幂等复用（`reused`），多条或不匹配时停止。
- **写后验证**：新建后立即读回校验 `OPEN`、标题、标签与正文（附本地图片/视频时跳过正文逐字比对，但仍核验状态、标题与标签）。
