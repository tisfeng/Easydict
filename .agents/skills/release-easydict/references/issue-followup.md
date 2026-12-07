# 发布后 Issue 跟进

当用户调用 `issue-followup plan|apply|resume <version>`，或主发布流程在远程验证成功后
进入 Issue 阶段时，读取本文档。关联和解决判断同时遵循
[issue-followup-policy.md](issue-followup-policy.md)。

## 发布收尾

`release-easydict.sh publish` 和 `release` 在 ASC 完成远程发布验证后进入收尾。收尾持有
版本写锁，按顺序核验发布来源与正文摘要、收集 Issue 证据、执行通知和关闭、在清理前把
审计详情写入完成记录、预览并清理本地归档，最后报告发布完成。完成记录保留在
`.tmp/release/asc/completion/<run-id>.json`，清理保留跨版本缓存。

存在候选 Issue 且需要证据决策时，脚本保留候选并返回待处理状态。按
[决策策略](issue-followup-policy.md)审阅并写入脚本提示的 `decisions.json`，执行
`release-easydict.sh resume <run-id>`。若旧版 beta 在待决策期间已被后续版本合法晋升为
`stable`，只要公开 feed 或 `channel-transition.env` 存在明确晋升证据，恢复时会继续完成
并同时记录初始与实测 channel（不允许无证据或从 `stable` 降级为 `beta`）。无候选
Issue 时自动生成空决策，仍会执行无关联 PR 通知。

任一步骤失败时用同一 run ID 恢复。已通过的 ASC 发布阶段和已完成的跟进阶段会跳过。
部分通知成功时沿用冻结证据和决策，刷新 GitHub 状态并仅识别可信发布身份发出的独立行版本
通知标记（不采信外部评论文本）。归档已清理时，同一命令读取完成记录并显示结果。

## 动作与授权

- `issue-followup plan <version>`：重新收集 GitHub 证据并生成计划和固定汇总；允许写入
  `.tmp` 下被忽略的本地状态，不评论或关闭 Issue。
- `issue-followup apply <version>`：先完整执行一次最新 `plan`，冻结本批次后再评论和
  关闭 Issue。用户不需要提前调用独立 `plan`，旧的未执行计划也不能直接作为执行源。
- `issue-followup resume <version>`：复用中断 `apply` 的冻结候选和决策，刷新当前
  Issue 状态，只重试尚未完成的远程动作。

`apply` 和 `resume` 只有在用户明确请求具体版本，或同一用户请求已经授权
`publish`/`release` 且版本通过远程发布验证后，才允许修改 GitHub。Issue 阶段不得
发布、编辑、删除 GitHub Release，也不得修改 prerelease 状态。

要求目标版本已经在 GitHub 真实公开发布。`apply --execute` 禁用 `--release-json`（仅
`plan` 与未执行预览可使用离线夹具），强制核验实时 Release ID、URL、非 Draft 状态与
已冻结笔记/已同步笔记摘要；并发写由版本 `flock` 序列化。channel 由 GitHub Release 实际
状态结合已记录初始发布证据和合法晋升证据确定；不支持的降级或未经证实的频道变化必须停止。

## `plan`

1. 捕获精确版本的已发布 GitHub Release 及其 PR 条目。
2. 获取每个 merged PR 的作者和 bot 标记，先按统一发布策略排除机器人 PR；对其余 PR
   收集模板区域声明的关联 Issue 和兼容弱引用，解析 GitHub 实体并排除 PR 编号碰撞。
3. 逐个检查候选 Issue 与全部 source PR，按照
   [issue-followup-policy.md](issue-followup-policy.md) 生成且只生成一条 schema-v3 决策。
4. 验证候选来源哈希和全部决策，再生成 `plan.json` 与 `summary.md`。
5. 输出 Issue 三类汇总和“无关联 issue 的 PR 通知”汇总后停止，不执行任何 GitHub 写入。

## `apply`

1. 重新执行完整 `plan` 流程，替换更早但尚未执行的计划。
2. 将候选、决策、发布来源与计划冻结为同一个执行批次。
3. 先运行不带 `--execute` 的本地预览（不会覆盖已执行的 `plan.json`）；通过后再以相同输入追加 `--execute`。
4. 评论统一通过 REST `issues/{number}/comments` 发布并回写 `comment_id`、`comment_url` 后
   再关闭 Issue，若在本次执行后曾被维护者人工重新打开则保留开启并记录状态，不盲目二次关闭；
   所有通知与关闭完成后再次刷新并逐项核对 `comment_id` 与最终 Issue `state`/`state_reason`。

## `resume`

1. 要求状态目录中存在 schema-v3 冻结批次；不得导入或覆盖旧 schema 状态。
2. 验证冻结的候选、决策和来源哈希，然后重新运行 `apply --execute`。
3. 版本通知标记用于防止重复评论；仅对首次由本版本流程关闭的开放 Issue 执行关闭，若在本次关闭后曾被维护者人工重新打开则保留开放状态并记录，不再盲目二次关闭。
4. 最终核验通过后，保存 Issue 汇总并按 [Release 生命周期](release-workflow.md)
   预览、执行该版本本地清理；清理失败不重做 Issue 远程动作。

## 状态目录

只使用 `.tmp/release/<version>/state/issue-followup/`：

- `release-content.json`：已发布 Release 和精确 PR 条目。
- `candidates.json`：PR 作者、bot 分类、引用、Issue 和评论快照。
- `decisions.json`：逐 Issue 的关联和解决决策；无 Issue PR 不伪造 Issue 决策。
- `plan.json`：确定性执行批次。
- `summary.md`：Issue 三类和无关联 PR 通知汇总。
- `actions.json`：逐 Issue 和 PR 的远程动作进度。

schema-v1 文件是审计数据，不自动复用、迁移或删除。

## 固定汇总

始终按以下顺序输出标题；空分组也必须包含 `- 无`：

1. `关闭 issue 并已通知`
2. `仅发通知`
3. `未关闭的相关 issue`
4. `无关联 issue 的 PR 通知`

每个可见 Issue 和 PR 都必须使用 Markdown 链接。第三组必须提供来自已验证决策的具体
原因。机器人 PR、编号碰撞和无关引用只保留在机器审计中；人工无 Issue PR 进入第四组。

## Helper 命令

以下命令均从仓库根目录执行。

先创建状态目录并捕获 Release：

```bash
mkdir -p .tmp/release/<version>/state/issue-followup

python3 .agents/skills/release-easydict/scripts/release_content.py capture \
  --repo tisfeng/Easydict \
  --version <version> \
  --output .tmp/release/<version>/state/issue-followup/release-content.json
```

收集候选：

```bash
python3 .agents/skills/release-easydict/scripts/release_issues.py collect \
  --repo tisfeng/Easydict \
  --version <version> \
  --content .tmp/release/<version>/state/issue-followup/release-content.json \
  --output .tmp/release/<version>/state/issue-followup/candidates.json
```

按照决策策略生成 `decisions.json`，外层格式为：

```json
{
  "schema_version": 3,
  "source_sha256": "copy from candidates.json",
  "decisions": []
}
```

验证决策：

```bash
python3 .agents/skills/release-easydict/scripts/release_issues.py validate \
  --candidates .tmp/release/<version>/state/issue-followup/candidates.json \
  --decisions .tmp/release/<version>/state/issue-followup/decisions.json
```

生成计划和汇总：

```bash
python3 .agents/skills/release-easydict/scripts/release_issues.py plan \
  --repo tisfeng/Easydict \
  --version <version> \
  --candidates .tmp/release/<version>/state/issue-followup/candidates.json \
  --decisions .tmp/release/<version>/state/issue-followup/decisions.json \
  --plan .tmp/release/<version>/state/issue-followup/plan.json \
  --summary .tmp/release/<version>/state/issue-followup/summary.md
```

预览和执行使用相同参数；只有第二次追加 `--execute`：

```bash
python3 .agents/skills/release-easydict/scripts/release_issues.py apply \
  --repo tisfeng/Easydict \
  --version <version> \
  --candidates .tmp/release/<version>/state/issue-followup/candidates.json \
  --decisions .tmp/release/<version>/state/issue-followup/decisions.json \
  --plan .tmp/release/<version>/state/issue-followup/plan.json \
  --summary .tmp/release/<version>/state/issue-followup/summary.md \
  --state .tmp/release/<version>/state/issue-followup/actions.json
```

`resume` 保留冻结输入并重新运行上述 `apply --execute`。helper 会跳过已有版本通知，但
仍会关闭当前开放且已解决的 Issue。

## 失败处理

- 收集、决策或计划失败时不执行任何 GitHub 写入。
- `apply` 部分失败时保留已发布 Release 和全部已完成动作，不做回滚。
- 主发布流程（`publish` / `release`）若在 Issue 跟进或收尾阶段中断，应报告“发布成功，但
  issue 后续处理或归档清理未完成”，并提供主流程恢复命令：

  ```bash
  ./.agents/skills/release-easydict/scripts/release-easydict.sh resume <run-id>
  ```
- 若只需要单独继续发布后的 Issue 跟进，使用 Skill 动作 `issue-followup resume <version>`。
