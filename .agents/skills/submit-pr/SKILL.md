---
name: submit-pr
description: 创建或复用当前 checkout 已提交变更的 GitHub PR，必要时推送任务分支。PR 审查使用 review-pr；仅本地提交使用 git-commit。
---

# 提交 GitHub PR

根据当前 Git checkout 的已提交变更规划、创建或复用 GitHub Pull Request。`<submit-pr-skill-dir>` 指实际加载的本 Skill 目录。PR 正文只使用 Skill 自带的 [固定模板](assets/pull_request_template.md)；禁止发现、读取或合并目标仓库的 GitHub PR 模板。

## 模式与授权

- `plan`：只读发现拓扑与预览范围、标题、正文、base、head 和 push remote，不 fetch、建分支、写文件、push 或建 PR。
- 默认：在明确 PR 交付授权下 fetch 精确 base、推送任务分支、创建或复用 PR 并验证最终远程状态。
- `draft`：与默认模式相同，但创建 Draft PR。

用户未指定时使用默认模式；只读、确认、暂缓和范围限制持续有效。分支命名依赖同级完整安装的 `git-commit`（只用其 [统一规范与工具](../git-commit/references/branch-naming.md)，仅需提交既有 staged 内容时才走其提交流程）；依赖缺失时可在报告已知事实后停止于任何 Git 写入前，不复制规则。

## 主流程

1. 读取 [工作流契约](references/workflow.md)，确定英文标题、正文语言、固定正文、关联证据、Issue 策略、拓扑与恢复规则。
2. 记录 `HEAD`、分支与 staged/unstaged/untracked 边界；detached checkout 按统一命名规范与 `validate` 确定字面名并在本轮 `plan`/`apply` 显式传入 `--head-branch`（调用 Agent 不在 helper 外建/切分支）。
3. 仅当存在待提交 staged 内容、需确认分支安全后再提交或 `git-commit` 前置时先运行 `preflight`；工作树已干净时可直接跳过 `preflight`。当前分支与 base/default 同名，或显式 `--head-branch` 与保护分支同名时一律停止。
4. `plan` 模式预览完整 PR（缺少提交或 cached base 时只报告缺口，不写入）。
5. 默认/`draft` 模式要求工作树安全可交付：有 unstaged 或 untracked 内容时停止（不运行 `git add`）；仅 staged 非空时按宿主规则用 `git-commit` 提交；工作树干净时复用已有提交。fetch base 后核对 `<base-remote>/<base>..HEAD` 范围非空且包含 base（不自动改写历史）。
6. 核查关联 Issue/PR，优先复用本次验证中已脱敏的媒体材料，起草正文并运行 `plan` 展示语言来源与完整预览（用户要求确认或暂缓时停止）。
7. 使用相同参数及预览回执中的 `--expected-head-sha` 运行 `apply`（`draft` 加 `--draft`）。
8. 若有建后补传媒体，按 [验证附件交付](references/workflow.md#验证附件交付) 在网页端上传并更新正文，最后报告 PR URL、base/head 仓库与分支、head SHA、Draft、分支/push/PR 动作、附件结果及本轮新建提交的 `git-commit` 完整回执。

## 安全、完成与停止

- 只支持 GitHub remote；拓扑歧义时要求显式参数，不创建 fork。
- 不 force push，不 rebase、merge、reset、stash、删 remote/分支，不切换 checkout 或推送保护分支；detached checkout 仅在 `apply` 内创建/复用分支 ref 而不改变 checkout 状态。
- 不自动添加 reviewer、label、milestone 或 project，不 merge PR、评论或关闭 Issue；默认不等待 CI（仅用户或宿主规则要求时另查）。
- 仅在 `apply` 成功且 `pr_verification.status == "passed"` 后才可报告 PR 已验证；身份/范围漂移、不匹配或校验失败时保留已完成动作并停止，不覆盖维护者编辑或重复新建 PR。
