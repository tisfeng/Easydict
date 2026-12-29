# 提交信息契约

起草或创建提交前核对真实 diff（创建提交时以对应批次真实 staged diff 为准）。

[`validate-commit-message.py`](../scripts/validate-commit-message.py) 强制校验格式、区块、分隔线、`References:` 与 `Co-authored-by:` 语法。

## 语言与结构

- **语言与模式**：**默认使用双语（`bilingual`）**（本地语言区块 + 空行 + 70 个 `-` + 空行 + 英文区块，不加 `Chinese:`/`English:` 标签）；**允许用户覆盖**（用户明确指定单语或处于纯英文对话时用 `english`）。
- **正文结构**：简单或琐碎改动允许**仅写清晰标题**或极简自由说明；非琐碎改动推荐说明背景、变更与影响（中文常用 `背景：`、`变更：`、`影响：`，英文常用 `context: `、`change: `、`impact: `，小改动无需写满三段）。
- **标题**：`type(scope): subject`（`<= 80` 字符，无句末标点），英文 subject 用祈使式小写。
  - 双语区块的 `type`、`scope`、`!`、`BREAKING CHANGE:` 及 `References:` URL 列表与顺序须一致。
  - 仅不兼容变更使用 `!` 或区块末尾 `BREAKING CHANGE:` footer。

## 外部引用与共同作者

- **外部引用（`References:`）**：若有 `BREAKING CHANGE:`，先写该 footer，再空一行写 `References:`。
  - 仅当请求、已采纳调查或 staged 内容包含直接影响本次动机、诊断、设计或验证的外部 PR、Issue、thread、文档或网页时，在每个语言区块末尾添加 `References:`（双语两区块各 1 份相同 URL）。
  - 优先按首个语言区块正文的首次出现顺序去重排列；正文未提及时按已采纳证据的首次出现顺序排列。
  - 使用精确 canonical URL（不用仓库首页、搜索页或裸编号；目标无法唯一确认时不猜测，先报告缺失信息），不使用 `Closes:`/`Fixes:`/`Resolves:`；正文须说明引用关系及证据边界。
- **共同作者（`Co-authored-by:`）**：采纳他人定位/原型另行实现或共同完成同一提交时，可在整条消息最末尾附加全局 `Co-authored-by: <Name> <<email>>`（双语只放英文区块之后，不跨区块重复）。
  - 优先使用原 PR 公开 `Author` 与邮箱（含 `users.noreply.github.com`），不得猜测或暴露私人邮箱。

完整双语示例（单语仅保留英文区块及可选末尾全局 trailer）：

```text
fix(files): 原子写入后同步失效缓存哈希

背景：连续写入文件时仅更新内容而未刷新版本号与缓存哈希，导致后续读取命中旧快照。

变更：在原子写入提交前同步更新版本与内容哈希，并保留既有并发锁边界。

影响：连续写读不再命中过期内容；沿用原 PR 作者定位的复现路径并保留其共同作者署名。

References:
- 原 PR 复现分析: https://github.com/example/project/pull/123

----------------------------------------------------------------------

fix(files): invalidate cached hash after atomic write

context: Rapid consecutive writes updated file contents without refreshing the version or cached hash, causing subsequent reads to hit stale snapshots.

change: Update the version and content hash before committing the atomic write while preserving existing concurrency locking.

impact: Consecutive write-read sequences no longer hit stale content; retain co-author attribution for the original PR author's reproduction analysis.

References:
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

纯格式错误可直接修正重跑；若候选内容或已确认消息发生实质变化，须重新展示并在确认模式重新批准。提交后通过 `git show -s --format=%B HEAD` 核对真实消息未漂移。
