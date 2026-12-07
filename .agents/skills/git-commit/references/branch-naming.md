# 统一分支命名

本文件是 Agent 拟定分支名的唯一规则入口；生成、分类与校验由 [`branch_name.py`](../scripts/branch_name.py) 实现（运行 `--help` 查看全部子命令与参数）。命名只返回名称，不创建或切换分支；操作授权与保护分支检查由调用方负责。

## 名称来源与格式

- 用户明确指定名称时，使用该 Git 合法字面名称（不把 `@{-1}` 等简写当作名称）；既有分支不因格式自动重命名。
- Agent 拟定开发任务名时只使用下表默认格式，不以 Agent、客户端或模型名作前缀；PR 审查和发布同步分支只用专用格式。

| 用途 | 格式 |
| --- | --- |
| 开发任务 | `<type>/<english-kebab-case-summary>`；`type` 含义见[提交信息契约](commit-message.md#type-指南) |
| PR 审查 | `review/pr-<number>-<sha10>` |
| latest-base 审查 | `review/pr-<number>-merge-<sha10>` |
| 发布同步 | `release/sync-<version>` |

任务摘要使用简洁英文 lowercase kebab-case 概括实际变更；Agent 从任务与只读 diff 选择最窄 `type` 并传入脚本。

## 调用方式

```bash
python3 <git-commit-skill-dir>/scripts/branch_name.py task --type fix --summary remove-github-models
python3 <git-commit-skill-dir>/scripts/branch_name.py review --pr 42 --sha <head-sha> [--merge-latest]
python3 <git-commit-skill-dir>/scripts/branch_name.py release --version 2.25.0
python3 <git-commit-skill-dir>/scripts/branch_name.py validate --name <explicit-name>
python3 <git-commit-skill-dir>/scripts/branch_name.py is-task --name <existing-name>
python3 <git-commit-skill-dir>/scripts/branch_name.py candidate --name <name> --number 2
```

- `is-task` 仅以退出码报告（0 是，1 否），输入错误退出 2；冲突候选按原名、`-2`、`-3` 递增，消费端自行核对占用、身份与保护分支检查。
- Python 消费端可加载同文件函数（`task_name`、`is_task_name`、`validate_literal`、`review_name`、`release_name`、`candidate_name`）。`submit-pr`、`review-pr`、`worktree-rebase-merge` 依赖同级完整安装的 `git-commit`，缺失时报告安装要求而不另写规则。
