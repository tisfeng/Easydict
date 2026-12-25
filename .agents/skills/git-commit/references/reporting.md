# 统计与提交回执

创建提交成功、多提交拆分中途停止或汇报已有提交/范围时读取，以真实 Git 对象与原生 `--shortstat` 输出为准。

## 变动统计

```bash
git show --shortstat --format= <full-commit-hash>
git diff --shortstat <target-commit>...<source-commit>
git diff --shortstat <initial-head> <final-head>
```

## 回执证据与契约

提交后收集 `git rev-parse HEAD`、`git show -s --format=%B <hash>`、`git branch --show-current`、`git status --short` 及上述 `--shortstat` 统计。

用户可见回执须完整保留以下结构与字段（英文任务翻译标签并保持字段顺序，`实际提交信息` 与 Git 原文完全一致）：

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

- **单次与已有范围**：本次创建且核对真实消息与预览一致写“通过”。
  - 复用已有提交时注明动作未创建、提交后校验写“未执行（本次复用已有提交）”。
  - 汇报已有提交范围时列出每个完整 hash 与 subject，注明未创建提交和未执行提交后校验，并输出范围 `git diff --shortstat` 统计（不用单条 message 代表整个范围）。
- **多提交拆分新建（或中途停止）**：
  - 复用上方 `提交结果` 字段。动作写 `已分批创建 <n> 个提交`（或 `部分创建（第 <i>/<n> 批停止：<reason>）` / `未创建提交（第 1/<n> 批停止：<reason>）`）。
  - `Commit` 写 `<initial-head>..<last-hash>`（仅 1 条写 `<full-hash>`，0 条省略）。
  - `变动统计` 用 `git diff --shortstat <initial-head> <final-head>`（0 条省略）。
  - 附上最终 `git status --short`。
  - 下方按创建顺序逐条列出每批新建提交的完整 hash、各自 `git show --shortstat --format= <hash>` 与完整实际提交信息（`text` 代码围栏）。
  - 若中途停止，在末尾简述停止原因、当前索引状态与剩余未执行批次（第 `i` 批已入库但批后核验失败时注明第 `i` 批待复核，仅将 `i+1..n` 批列为未执行）。
