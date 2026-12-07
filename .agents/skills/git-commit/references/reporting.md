# 统计与提交回执

创建提交成功或汇报已有提交/范围时读取，以真实 Git 对象与原生 `--shortstat` 输出为准。

## 变动统计

```bash
git show --shortstat --format= <full-commit-hash>
git diff --shortstat <target-commit>...<source-commit>
```

## 回执证据与契约

提交后收集 `git rev-parse HEAD`、`git show -s --format=%B HEAD`、`git branch --show-current`、`git status --short` 及上述 `--shortstat` 统计。用户可见回执须完整保留以下结构与字段（英文任务翻译标签并保持字段顺序，`实际提交信息` 与 Git 原文完全一致）：

````markdown
提交结果

- 动作：已创建提交
- Commit：`<full-hash>`
- 分支：`<branch>`
- 提交后校验：`<validation-status>`
- 工作树：`干净` or `保留未提交变更`
- Push：未执行
- 变动统计：`<shortstat output, e.g. 3 files changed, 42 insertions(+), 10 deletions(-)>`

实际提交信息

```text
<exact output of git show -s --format=%B HEAD>
```
````

- 本次创建且核对真实消息与预览一致写“通过”；复用已有提交时注明动作未创建、提交后校验写“未执行（本次复用已有提交）”。
- 多提交范围列出每个完整 hash 与 subject，注明未创建提交和未执行提交后校验，并输出范围 `git diff --shortstat` 统计（不用单条 message 代表整个范围）。
