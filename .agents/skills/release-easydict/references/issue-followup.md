# 发布后 Issue 跟进

当用户调用 `issue-followup plan|apply|resume <version>`，或主发布流程在远程验证成功后进入 Issue 阶段时读取本文档；关联与解决判断遵循 [issue-followup-policy.md](issue-followup-policy.md)。

## 发布收尾

`publish` / `release` 在远程验证通过后持有版本写锁，按顺序核验发布来源、收集证据、通知并关闭已解决 Issue、写入完成记录 `.tmp/release/asc/completion/<run-id>.json` 并清理版本归档（保留跨版本缓存）。

- 若存在需决策的候选 Issue，脚本会暂停并返回待处理状态；按 [issue-followup-policy.md](issue-followup-policy.md) 写入脚本提示的 `decisions.json` 后运行 `release-easydict.sh resume <run-id>`（待决策期间合法晋升 `stable` 时保留初始与实测 channel，禁止无证据或逆向降级）。无候选时自动生成空决策并继续无关联 PR 通知。
- 任一步骤失败用同一 run ID 恢复，已通过阶段自动跳过（部分通知成功时仅识别可信发布身份的独立行版本标记，不采信外部评论）。

## 动作与授权

- `issue-followup plan <version>`：收集 GitHub 证据并生成计划与汇总（只写入被忽略的 `.tmp/` 状态，不修改 GitHub）。
- `issue-followup apply <version>`：实时重跑 `plan` 冻结批次，先本地预览再加 `--execute` 写入 GitHub；**禁止传旧计划或 `--release-json` 离线夹具**。仅在用户明确请求具体版本或已授权的 `publish`/`release` 远程验证通过后才允许写入；不得修改 GitHub Release 或 prerelease 状态。
- `issue-followup resume <version>`：仅恢复 schema-v3 冻结批次，复核哈希后重跑 `apply --execute`；若首次关闭后被维护者人工重开，则保留开放并记录，不再二次关闭。完成后执行本地清理（清理失败不重做远程动作）。

## 状态目录

只使用 `.tmp/release/<version>/state/issue-followup/`（不复用、迁移或删除 schema-v1 审计文件）：
- `release-content.json`、`candidates.json`、`decisions.json`（`schema_version: 3`）、`plan.json`、`summary.md`、`actions.json`。

## 固定汇总

始终按以下顺序输出标题；空分组也必须包含 `- 无`：

1. `关闭 issue 并已通知`（关闭状态为 Done）
2. `仅发通知`
3. `未关闭的相关 issue`
4. `无关联 issue 的 PR 通知`

每个可见 Issue 和 PR 须使用 Markdown 链接；第三组须给出已验证决策的具体原因；机器人 PR、编号碰撞和无关引用只留存审计数据，人工无 Issue PR 进第四组。

## Helper 命令

底层脚本按顺序由主流程调用（各子命令参数详见 `--help`）：
1. `release_content.py capture` → 生成 `release-content.json`
2. `release_issues.py collect` → 生成 `candidates.json`
3. 生成 schema-v3 `decisions.json`（含 `"schema_version": 3`, `"source_sha256"`, `"decisions": [...]`）并用 `release_issues.py validate` 校验
4. `release_issues.py plan` → 生成 `plan.json` 与 `summary.md`
5. `release_issues.py apply` → 先不带 `--execute` 预览，再带 `--execute` 执行并写入 `actions.json`

## 失败处理

- 收集、决策或计划失败时不执行 GitHub 写入；`apply` 部分失败保留已发布 Release 与已完成动作，不做回滚。
- 主发布流程在收尾中断时报告“发布成功，但 issue 后续处理或归档清理未完成”，并提供恢复命令 `./.agents/skills/release-easydict/scripts/release-easydict.sh resume <run-id>`；仅继续独立跟进时使用 Skill 动作 `issue-followup resume <version>`。
