---
name: submit-pr
description: 创建或复用当前 checkout 已提交变更的 GitHub PR，必要时推送任务分支。PR 审查使用 review-pr；仅本地提交使用 git-commit。
---

# 提交 GitHub PR

基于当前 Git checkout 的已提交变更规划、创建或幂等复用 GitHub Pull Request。`<submit-pr-skill-dir>` 指实际加载的本 Skill 目录。

PR 正文只使用自带[固定模板](assets/pull_request_template.md)，禁止读取或合并目标仓库模板。分支命名与按需提交依赖同级安装的 `git-commit`（[统一分支命名](../git-commit/references/branch-naming.md)）；缺失时停止于任何 Git 写入前并报告缺口。

## 模式与授权

- **`plan`**：只读预览范围、标题、正文、base、head 与 push remote，不 fetch、建分支、push 或建 PR。
- **默认**：fetch 精确 base、推送任务分支、创建或复用 PR 并核验远程状态。
- **`draft`**：同默认模式，创建 Draft PR。

用户未指定时使用默认模式；只读、确认、暂缓与范围限制优先。

## 主流程

1. 读取[工作流契约](references/workflow.md)，确定英文标题、正文语言、关联证据、Issue 策略、拓扑与附件规则。
2. 记录 `HEAD`、分支与工作树状态；若为 detached checkout，按统一分支命名确定字面名并在后续 `plan`/`apply` 传入 `--head-branch`（不在脚本外手动切分支）。
3. 若存在待提交 staged 内容、需在提交前确认分支安全，先运行 `preflight`；工作树已干净时可直接跳过。**当前分支与 base/default 同名，或 `--head-branch` 与保护分支同名时一律停止**（前者须先切新建任务分支后重跑，保留已有提交）。
4. 工作树安全检查：
   - `plan` 模式直接执行只读 `plan`（缺少提交或 cached base 时只报告缺口）。
   - 默认/`draft` 模式若有 unstaged 或 untracked 内容时停止（不运行 `git add`）；仅 staged 非空时按宿主规则先用 `git-commit` 提交；工作树干净时直接继续。
5. 核查关联 Issue/PR，按[验证附件交付](references/workflow.md#验证附件交付)准备脱敏媒体材料，运行 `plan` 展示语言来源与完整预览（用户要求确认或暂缓时停止）。
6. 使用相同参数及预览回执中的 `--expected-head-sha` 运行 `apply`（`draft` 加 `--draft`）。
7. 若有建后补传媒体，按[验证附件交付](references/workflow.md#验证附件交付)在网页上传并更新正文。报告 PR URL、base/head 仓库与分支、head SHA、Draft、分支/push/PR 动作、附件结果及本轮新建提交的 `git-commit` 回执。

## 安全红线

- 仅支持 `github.com` remote；拓扑歧义时停止并要求显式参数，不创建 fork。
- 不 force push，不 rebase、merge、reset、stash、删 remote/分支、不切换 checkout 或推送保护分支。
- 不自动添加 reviewer、label、milestone 或 project，不 merge PR、评论或关闭 Issue；默认不等待 CI。
- 仅在 `apply` 成功且 `pr_verification.status == "passed"` 后可报告 PR 已验证；漂移或校验失败时停止，不覆盖维护者编辑或重复建 PR。
