# 统一分支命名

生成、分类与校验由 [`branch_name.py`](../scripts/branch_name.py) 实现（参数见 `--help`）。本工具只返回合规名称，不创建或切换分支。

## 名称来源与格式

- 用户明确指定名称时，直接校验并使用该 Git 合法字面名（不把 `@{-1}` 等简写当作名称）；既有分支不因格式自动重命名。
- Agent 拟定开发任务分支名时使用下表格式，不以 Agent、客户端或模型名作前缀。

| 用途 | 格式 |
| --- | --- |
| 开发任务 | `<type>/<english-kebab-case-summary>`；`type` 见[提交信息契约](commit-message.md#type-指南) |
| PR 审查 | `review/pr-<number>-<sha10>` |
| latest-base 审查 | `review/pr-<number>-merge-<sha10>` |
| 发布同步 | `release/sync-<version>` |

任务摘要使用简洁英文 lowercase kebab-case；从任务与只读 diff 选择最窄 `type` 传入脚本。

## 调用方式

```bash
python3 <git-commit-skill-dir>/scripts/branch_name.py task --type fix --summary remove-github-models
python3 <git-commit-skill-dir>/scripts/branch_name.py review --pr 42 --sha <head-sha> [--merge-latest]
python3 <git-commit-skill-dir>/scripts/branch_name.py release --version 2.25.0
python3 <git-commit-skill-dir>/scripts/branch_name.py validate --name <explicit-name>
python3 <git-commit-skill-dir>/scripts/branch_name.py is-task --name <existing-name>
python3 <git-commit-skill-dir>/scripts/branch_name.py candidate --name <name> --number 2
```

- `is-task` 以退出码返回结果（0 是，1 否，输入错误 2）；冲突候选按原名、`-2`、`-3` 递增。
- Python 消费端可直接导入 `task_name`、`is_task_name`、`validate_literal`、`review_name`、`release_name`、`candidate_name`。
