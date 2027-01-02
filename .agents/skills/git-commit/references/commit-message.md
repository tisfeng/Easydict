# 提交信息契约

起草或创建提交前核对真实 diff（创建提交时以对应批次真实 staged diff 为准）。

[`validate-commit-message.py`](../scripts/validate-commit-message.py) 强制校验格式、区块、分隔线、`References:` 与 `Co-authored-by:` 语法。

## 语言与结构

- **语言与模式**：默认双语（`bilingual`），依次写中文区块、空行、70 个 `-`、空行、英文区块，不加语言标签。用户明确指定单语或处于纯英文对话时用 `english`。
- **标题**：`type(scope): subject`（`<= 80` 字符，无句末标点），英文 subject 用祈使式小写。
  - 双语区块的 `type`、`scope`、`!`、`BREAKING CHANGE:` 及 `References:` URL 列表与顺序须一致。
  - 仅不兼容变更使用 `!` 或区块末尾 `BREAKING CHANGE:` footer。

### 标题末尾的 Issue 编号

- 逐条提交判断。请求、已核实的上下文或本批 diff 明确表明该提交直接实现或修复同仓 Issue 时，自动在标题末尾追加编号。没有明确关联就省略，不猜测，也不为补编号强制搜索。仅供参考的 Issue、跨仓 Issue 和 PR 不进标题。
- 按 `References:` 中的顺序选前两个直接关联的不同 Issue。用一个半角空格分隔标题和每个编号，如 `fix(cache): 刷新缓存 #12 #34`。编号为无前导零的正整数，双语标题须同号同序。含后缀的整行最多 80 个字符，优先精简标题措辞。
- 所有关联 Issue（含标题中列出的及超出两个的）仍在各语言区块的 `References:` 中保留完整 URL，不使用自动关单语句。起草时核实仓库、类型和关联性，脚本只校验后缀格式、去重和双语一致性。

## 正文

标题后空一行，固定按下表写前三段。复杂提交有实质设计取舍时，最后追加第四段，不为凑数重复前文。

| 中文 | 英文 | 内容 |
| --- | --- | --- |
| 背景： | Context: | 原有行为、问题或约束，为什么要改 |
| 变更： | Changes: | 具体改了什么，关键行为如何实现 |
| 影响： | Impact: | 对用户、调用方或维护者的结果，兼容性与剩余限制 |
| 设计取舍： | Trade-offs: | 选择依据、考虑过的替代方案与接受的代价 |

段间空一行。中文全角冒号后紧接正文，英文标签按表中大小写，半角冒号后加一个空格。每段可写多句、自然折行，不限字数。续行不得另起标签，不接受自造标签或无标签正文。常规验证不单列，有长期价值的结论写入影响。

双语区块的标签、顺序、段数和语义须逐段对应。脚本校验结构，起草者对照 diff 核实语义与取舍。

只有纯拼写、排版等无需上下文的琐碎修改才可显式使用 `--short`，每个语言区块仅写标题，相关署名等元数据仍按下文处理。不按改动行数判断，一行行为变更也须写正文。默认拒绝仅标题，简短模式拒绝正文。

## 外部引用与共同作者

- **外部引用（`References:`）**：若有 `BREAKING CHANGE:`，先写该 footer，再空一行写 `References:`。
  - 仅当请求、已采纳调查或 staged 内容包含直接影响本次动机、诊断、设计或验证的外部 PR、Issue、thread、文档或网页时，在每个语言区块末尾添加 `References:`（双语两区块各 1 份相同 URL）。
  - 优先按首个语言区块正文的首次出现顺序去重排列；正文未提及时按已采纳证据的首次出现顺序排列。
  - 使用精确 canonical URL（不用仓库首页、搜索页或裸编号；目标无法唯一确认时不猜测，先报告缺失信息），不使用 `Closes:`/`Fixes:`/`Resolves:`；正文须说明引用关系及证据边界。
- **共同作者（`Co-authored-by:`）**：采纳他人定位/原型另行实现或共同完成同一提交时，可在整条消息最末尾附加全局 `Co-authored-by: <Name> <<email>>`（双语只放英文区块之后，不跨区块重复）。
  - 优先使用原 PR 公开 `Author` 与邮箱（含 `users.noreply.github.com`），不得猜测或暴露私人邮箱。

完整双语示例（单语仅保留英文区块及可选末尾全局 trailer）：

```text
fix(files): 原子写入后同步失效缓存哈希 #42

背景：原 PR 复现了连续写入后读到旧快照的问题。写入时只更新了内容，版本号和缓存哈希仍指向旧数据。

变更：在原子写入提交前同步更新版本与内容哈希，并保留既有并发锁边界。

影响：连续写入后读取可得到最新内容。

设计取舍：为避免读线程在写入后异步刷新完成前命中旧值，选择在锁内同步更新哈希，代价是持锁时间增加。

References:
- 旧快照问题: https://github.com/example/project/issues/42
- 原 PR 复现分析: https://github.com/example/project/pull/123

----------------------------------------------------------------------

fix(files): invalidate cached hash after atomic write #42

Context: The original PR reproduced stale reads after consecutive writes.
Writes updated the content but left the version and cached hash unchanged.

Changes: Update the version and content hash before committing the atomic write under the existing lock.

Impact: Reads after consecutive writes return the latest content.

Trade-offs: Refresh the hash under the lock to prevent stale reads during an asynchronous refresh.
This holds the lock longer.

References:
- Stale snapshots: https://github.com/example/project/issues/42
- Original PR reproduction analysis: https://github.com/example/project/pull/123

Co-authored-by: Alice <12345678+alice@users.noreply.github.com>
```

## Type 指南

| Type | 用途 |
| --- | --- |
| `feat` | 新能力或行为 |
| `fix` | 缺陷/回归修复 |
| `docs` | 仅文档 |
| `style` | 仅格式 |
| `refactor` | 保行为重构 |
| `perf` | 性能优化 |
| `test` | 仅测试 |
| `build` | 构建/依赖/打包 |
| `ci` | CI 工作流 |
| `chore` | 其他维护 |
| `revert` | 回滚 |

- `scope` 优先具体模块名（如 `parser`、`api`、`settings`），避免 `app`、`misc` 等宽泛词。

## 提交前校验

通过 stdin 校验与预览完全一致的提交消息：

```bash
python3 "<git-commit-skill-dir>/scripts/validate-commit-message.py" --file - --mode <english|bilingual> <<'EOF'
<commit message>
EOF
```

英文简短模式示例（双语简短模式仍须保留两个标题与分隔线）：

```bash
python3 "<git-commit-skill-dir>/scripts/validate-commit-message.py" --file - --mode english --short <<'EOF'
docs(readme): correct a spelling mistake
EOF
```

纯格式错误可直接修正重跑；若候选内容或已确认消息发生实质变化，须重新展示并在确认模式重新批准。提交后通过 `git show -s --format=%B HEAD` 核对真实消息未漂移。
