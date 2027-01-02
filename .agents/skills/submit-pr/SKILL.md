---
name: submit-pr
description: 创建、复用或无损更新当前 checkout 已提交变更的 GitHub PR，必要时推送任务分支，核查关联 Issue 和更新推送后的开放审查线程，按授权跟进。PR 审查使用 review-pr；仅本地提交使用 git-commit。
---

# 提交 GitHub PR

基于当前 Git checkout 的已提交变更规划、创建、幂等复用或无损更新 GitHub Pull Request。`<submit-pr-skill-dir>` 指实际加载的本 Skill 目录。

PR 正文默认使用自带[固定模板](assets/pull_request_template.md)；若目标仓库存在明确的 PR 模板或必填章节要求，优先适配目标仓库模板并通过 `submit_pr.py` 的 `--body-file <path|->` 传入（更新已有 PR 时保留原结构并先读取远程原文）。

分支命名与按需提交依赖同级安装的 `git-commit`（[统一分支命名](../git-commit/references/branch-naming.md)）；缺失时停止于任何 Git 写入前并报告缺口。

新建正文让维护者在一分钟内读懂，按[写作规则](references/workflow.md#标题正文与关联证据)依次写为什么修改、主要变更、Agent 验证、人工验证、效果演示、关联 Issue 与 PR。

- 静态界面变化（含纯视觉调整）逐处附实测截图。已有界面默认用 `--compare` / `--compare-file` 对比同条件下的前后效果，新增界面附 After 图。仅时序变化可单用短录屏或 GIF，详见[验证附件交付](references/workflow.md#验证附件交付)。
- Agent 验证聚焦核心结果、未解决的重要失败和合并风险，人工验证仅列需人工确认的回归风险。仅当无界面变化、无可演示的行为变化且无附件时，才可省略演示。
- 参考 `plan` 的 `quality_warnings` 自行归纳精简，保留重要风险和未解决失败，不机械截断。
- 未测项仅披露与本次改动直接相关、可能影响合并判断的验证缺口。
- 更新时按完整差异重新归纳，保留维护者编辑、勾选状态与媒体，不自动迁移旧模板。
- 创建和更新均复用有效媒体链接。上传本地附件前核对 [`upload_target`](references/workflow.md#附件上传仓库与恢复)。上游可写时使用 gh，公开上游只读时仅可使用已核实属于当前账号的可写公开 head fork。上传中断时保留回执，重新预览后复用。

## 模式与授权

- **`plan`**：只读预览范围、标题、正文、diff、base、head 与 push remote，不 fetch、建分支、push 或修改 PR。
- **默认**：fetch 精确 base、推送任务分支，新建 Ready for review 的 PR 或幂等复用已有 PR，核验远程状态。
- **`draft`**：仅在用户明确要求草稿时新建 Draft PR，其余同默认模式。
- **`update`**：在已有开放 PR 的分支上检查描述漂移、保护维护者手工编辑与媒体、按需无损更新正文并快进推送新提交。

用户未指定时使用默认模式；只读、确认、暂缓与范围限制优先。分支已关联开放 PR 时走 `update` 流程，复用或更新均保留原有 Draft / Ready 状态。

## 主流程

1. 读取[工作流契约](references/workflow.md)，确定英文标题、正文语言、关联证据、Issue 策略、拓扑与附件规则。
2. 记录 `HEAD`、分支与工作树状态；若为 detached checkout，按统一分支命名确定字面名并在后续 `inspect`/`plan`/`apply` 传入 `--head-branch`（或 `--pr` 锁定已有 PR，不在脚本外手动切分支）。
3. 若存在待提交 staged 内容、需在提交前确认分支安全，先运行 `preflight`；工作树已干净时可直接跳过。
   - **当前分支与 base/default 同名，或 `--head-branch` 与保护分支同名时一律停止**（前者须先切新建任务分支后重跑，保留已有提交）。
4. 工作树安全检查：
   - `plan` 模式跳过干净检查，直接进入只读检查与预览（缺少提交或 cached base 时只报告缺口）。
   - 默认/`draft`/`update` 模式若有 unstaged 或 untracked 内容时停止（不运行 `git add`）；仅 staged 非空时按宿主规则先用 `git-commit` 提交；工作树干净时直接继续。
5. 新建与更新均须按[关联证据](references/workflow.md#标题正文与关联证据)逐项核查 Issue。
   运行只读 `inspect`（通过 `gh pr view` 读取远程当前 `title`、`body`、`updatedAt`、`commits` 与 `files`）确认分支是否已关联开放 PR：
   - **无开放 PR（新建流程）**：`update` 显式模式在此停止。\
     否则核查关联 Issue/PR，按[验证附件交付](references/workflow.md#验证附件交付)准备脱敏媒体材料，运行 `plan` 展示语言来源与完整预览（用户要求确认或暂缓时停止），草稿在预览和执行时均加 `--draft`。\
     按相同参数加 `--expected-plan-sha256 <plan_sha256>` 运行 `apply`，指纹变化时停止并重新预览。
   - **已有开放 PR（`update` 流程）**：按[已有 PR 更新与漂移检查](references/workflow.md#已有-pr-更新与漂移检查)执行推送前描述漂移检查与远程媒体保护。\
     有正文改动时基于 `inspect` 远程原文做最小编辑并通过 `--body-file <path|->` 传入，运行 `plan --update-existing` 预览 `body_diff`（无实质漂移时仅推代码；用户要求确认或暂缓时停止）。\
     获准补图或换图时优先按[附件流程](references/workflow.md#验证附件交付)在预览和执行中同传 `--allow-media-change --attach ./after.png`，复用已有 URL。\
     再带并发锁参数运行 `apply --update-existing` 并复核写后远程状态。\
     仅已有开放 PR 可在 base 领先或合并冲突时快进推送或只改描述。\
     按目标仓库实时分支引用判断 base 漂移（PR 的 `baseRefOid` 仅作元数据），按唯一 merge-base 核对完整差异，按旧远程 head 核对增量，报告 base 是否已包含在本地 HEAD 及 GitHub 合并状态。\
     仅 base 漂移或推送后编辑失败时按[恢复规则](references/workflow.md#已有-pr-更新与漂移检查)自动复查并安全重试一次。
6. 创建、更新或复用（含仅推代码）均按[验证附件交付](references/workflow.md#验证附件交付)逐处核对远程正文中的实测效果。缺图、失效、过时或无法核实时按未完成报告，仅在授权内补传。
7. 已有 PR 本轮推送新提交后，交付前必须按[推送后审查线程](references/workflow.md#推送后审查线程)检查并报告最新开放线程。仅推代码、恢复重试变为无推送或推送成功后后续步骤失败也不能漏查。
8. 按[关联 Issue 跟进](references/workflow.md#关联-issue-跟进)核对正文，按授权回帖并逐项报告结果。
   - 报告 PR 链接、base/head 仓库与分支、head SHA、Draft、分支/push/PR 动作、漂移检查与更新摘要、附件结果及本轮新建提交的 `git-commit` 回执。

面向用户的回复和报告中，每个 Issue 或 PR 编号都用 Markdown 直链指向对应原帖，跨仓库时在链接文字中标明 `OWNER/REPO#编号`。

## 安全红线

- 仅支持 `github.com` remote；拓扑歧义时停止并要求显式参数，不创建 fork。
- 不 force push，不 rebase、merge、reset、stash、删 remote/分支、不切换 checkout 或推送保护分支。
- 不自动添加 reviewer、label、milestone 或 project，不合并 PR，不关闭或重开 Issue。仅在明确授权范围内跟进关联 Issue 或回复、解决原审查线程。默认不等待 CI。
- 附件另查 `needs_media` 和 `attachments_status`，未齐时报告部分完成。仅在 `apply` 成功且 `pr_verification.status == "passed"` 后可报告 PR 已验证。
- 除上述受限恢复外，漂移、并发指纹冲突或校验失败时停止，不覆盖维护者编辑或重复建 PR。
