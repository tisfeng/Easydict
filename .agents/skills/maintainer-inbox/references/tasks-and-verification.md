# 任务位置、调度与验证

## 信任矩阵

先区分运行的代码来源，再选择验证环境，**不混淆两条路径**：

| 代码来源 | 适用场景 | 验证与隔离规则 |
| --- | --- | --- |
| **可信本地 `dev`** | 复现 Issue、开发本地修复、维护者自研提交 | 直接遵循 [`docs/agents/build-and-test.md`](../../../../docs/agents/build-and-test.md)（含 `xcode-build.sh verify` / `release-build`、Release 复用 Debug 权限与跨仓桌面 UI 队列）。允许复用本机 Debug 身份、签名与系统授权，验证后恢复设置并释放队列。**禁止**对可信本地代码附加无依据的“缺无凭证隔离环境即停止”条件。 |
| **外部不可信 PR** | 审查外部贡献者分支、冲突验证、主动修复外部 PR | 在无个人钥匙串、签名与 GitHub 写凭证的独立隔离副本中构建与运行；不运行 PR 分支内的脚本，不复用可信本地编译产物或本机密钥。 |

界面验证队列、构建复用与前后对比截图细节统一以 [`docs/agents/build-and-test.md`](../../../../docs/agents/build-and-test.md) 为准，本技能不再重复定义。

## 手动单个 PR

用户在当前 Easydict 对话直接指定单个 PR 或明确续办时，留在当前对话与工作树处理（优先于下文的跨对话交接）：

1. 手动审查、开发、更新正文或处理线程前先 `sync --numbers`，读 `show`、`flow status`，核对在途任务、关联 Issue、回执及远端 head/base。同会话续办复用登记，已有任务或未决写入先协调。查阅、方案和普通评论不登记。
2. 从当前工作树根目录调用可信本地 dev 的脚本，传 `flow` `{"op":"reserve","number":123,"role":"development","current":true}`。在任务分支开发前用同一角色 `bind` 当前 thread、worktree、branch。临时占用不计自动配额，不触发永久接管。自动维护继续同步，暂停该 PR 派工、标签、评论、线程、冲突处理和合并。长任务用 `touch`；`staleManualTasks` 须核对会话与工作树，确认已停止才手动 `force-release`。
3. 写前复核授权和版本，按项目流程推进；本次补丁和线程单独判断 UI 依赖。结束时重新同步，按[主状态](issues.md#标签与状态说明)核对标签与 `decide`，`ui-pending` 只写仍需前台实测的步骤。无外写授权仅记本地预期与差异。最后同角色 `finish` 传登记的 thread、已核对的远端 head 和 result（完成项、验证边界与下一步）；未启动用 `cancel-reservation`。交回恢复原派工，手动结果不充当独立复审或合并凭证。
4. 人工更新外部 PR 按上方信任矩阵验证；核对原仓库、分支、写权限、贡献者允许编辑、最新 head/base、CI 和署名后按授权普通推送原分支。不要强推或把自动修复的路径、文件类型与风险白名单套到手动开发。使用冲突发布链时保持绑定，执行 `conflict-plan` / `preview-conflict` / `resolve-conflict` 后再 `finish`。
5. 人工续办已交付 Issue 时优先复用原开发会话、工作树和 PR，先确认原关联仍适用，明确指令无需等待自动修复阶段。真正的同项或关联任务并发、未决写入和独立复审要求仍有效。

## 独立任务交接与调度

Issue 开发、批量任务及自动维护派工按任务隔离到**独立任务对话 + 独立工作树**（切目录或仅建分支不能替代隔离）：

1. **前置核查与预占**：
   - 先查 `flow status` 的 `active`、`tasks`、`prDevelopment` 与 `followups`，复用已有同角色任务对话，避免重复开发。
   - 自动重任务（开发、完整 PR 审查、UI 实测）最多并行 3 个，手动任务不占配额，同一编号的开发与复审串行。调用 `flow` `{"op":"reserve","number":123}`（PR 开发加 `"role":"development"`；仅前置复现加 `"purpose":"reproduction"`）成功后再启动。
2. **建分支与绑定**：
   - 新建 Issue 修复从最新可信 `dev` 创建[规范任务分支](../../git-commit/references/branch-naming.md)；已有 PR 从最新远端 `head` 在独立工作树推进原分支。
   - 立即 `flow bind` 记录会话 ID、工作树绝对路径与分支名，交接时写明原帖、基线、验证目标、授权范围与[署名清单](credits.md)。
3. **交付、交回与异常恢复**：
   - Issue 新建 PR（默认 Ready for review，关联 Issue 但不自动关闭）后，主会话核实提交与 PR 一致再执行 `flow handoff`（一次绑定双方、释放开发名额并列入复审）。
   - PR 开发或独立复审结束后核实工作已停，调用 `flow finish` 交回；未建 PR 的 Issue 同样用 `finish` 释放。
   - 任务支持从 `reserve` 或 `bind` 状态通过 `cancel-reservation` 取消；超时或失联槽位带有 TTL，长耗时 `task` 或 `patrol` 可周期性调用 `flow` `{"op":"touch", ...}` 刷新 `lastActiveAt` 心跳避免被 TTL 提前过期，卡死锁定时支持维护者通过 `flow force-release`（或 `patrol` 的 `reset`）显式释放，无需手工改库。
   - 验证遇排队、临时失败或环境受阻时按实记录并续办；确无法复现再向报告者一次询问最少必要信息。
