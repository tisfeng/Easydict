# 统计与提交回执

创建提交成功、多提交拆分中途停止或汇报已有提交/范围时读取，以真实 Git 对象与原生 `--shortstat` 输出为准。

## 变动统计

```bash
git show --shortstat --format= <full-commit-hash>
git diff --shortstat <target-commit>...<source-commit>
git diff --shortstat <initial-head> <final-head>
```

## 回执证据与契约

提交后核对 `git rev-parse HEAD`、`git show -s --format=%B <hash>`、`git branch --show-current`、`git status --short` 及 `--shortstat` 统计。

面向用户的汇报保持简洁、以真实 Git 结果为准，覆盖核心事实即可（无需套用固定表格，也不必每次附完整提交正文）：

- 动作（已创建提交 / 复用已有提交 / 分批创建 `<n>` 个提交）、分支、commit hash（或范围 `<initial>..<last>`）、`--shortstat` 变动统计、工作树状态与未 push 状态。
- 简短标题或摘要；**仅在用户要求查看原文、起草预览或 Git hook 改写了提交信息时**展开完整 `git show -s --format=%B HEAD` 原文。
- 多提交拆分时按顺序简列各提交 hash、标题与统计；中途停止时说明停止原因、当前索引状态与未执行批次。
