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

1. 先核查在途任务、远端 `head`/`base` 与当前工作树，在任务分支作业（不直接提交到 `dev`）。
2. 修改正文、普通开发、验证及处理线程直接走项目流程，无需派工或占用自动名额。复用原分支与工作树，写前复核同项及关联任务、工作树占用、远端版本和未决回执；写后用 `sync --numbers` 同步并回读。明确授权后按 `submit-pr` 更新，不因自动等待要求重复授权。
3. 使用收件箱冲突发布链或需要跨会话交接时，在当前工作树调用 `flow` `{"op":"reserve","number":123,"role":"development","current":true}`，再 `bind` 当前会话、工作树与分支；完成后以 `finish` 交回（尚未启动可用 `cancel-reservation`），不将手动对话留给自动巡查。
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
