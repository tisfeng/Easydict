# Release 生命周期执行契约

执行 `draft`、`publish`、`release` 或 Release `resume` 时读取本文档。本文件仅定义
Agent 必须遵守的动作选择、内容决策、外部写入和恢复契约。

## 本机 ASC 认证

运行生命周期前，按[维护指南的 App Store Connect API 账号配置](../../../../docs/releases/easydict.md#app-store-connect-api-账号)
准备仓库外的专用文件凭据，并使用其中的子 Shell 命令验证。路径、profile、权限要求和
环境隔离说明统一维护在该指南，认证由 `scripts/release-auth.sh` 校验；配置无效时停止，
不改用交互式钥匙串认证。不要为诊断或配置认证而自动开始或恢复 Draft。

## Git 与状态边界

- `draft` 生成、验证并提交 appcast，然后只推送指向 appcast 提交的
  [统一规范中的发布同步分支](../../git-commit/references/branch-naming.md) 和指向版本提交的版本 Tag；不得把 Draft 提交直接推送到
  `origin/dev` 或 `origin/main`。
- `publish` 在 GitHub Release 公开前完成 merge 预检（基于已冻结 Draft 提交与远端
  `dev`，拒绝 Draft 之后未经推送的本地 `dev` 提交）；公开 Release 后先验证 GitHub API
  资产元数据与 digest，以及匿名公开 ZIP、DMG、checksum 的 HTTP 和内容契约。通过后才基于
  已批准集成结果与最新远端引用构建发布提交（如远端 `main` 仅发生了兼容前向变化则受限调和），
  使用 `-c push.followTags=false` 与 `--force-with-lease` 按精确 commit OID 原子更新
  远程 `dev`、`main` 和临时发布分支，随后再以受保护快进方式尝试同步本地 `dev`。
- 远程验证通过后删除临时发布分支与临时锚定引用。版本 Tag 停留在版本元数据提交，`main`
  停留在公开的 appcast 提交，`dev` 停留在包含最新远端提交与 appcast 提交的集成结果。
- 协调器与阶段写锁采用持久化 `fcntl.flock`（`.tmp/release/locks/`，含版本锁、阶段写锁、
  跨版本发布全局锁 `publish-global.lock` 与未完成发布登记 `active-publication.json`）；
  Publish 失败时使用原 asc run ID 恢复，不手工 rebase 或强推这些引用。

Release 内容状态保存在 `.tmp/release/<version>/state/`：

- `release-notes.json`：冻结版本、Markdown SHA-256、渲染器标识和 HTML SHA-256。

Issue 状态只使用 `.tmp/release/<version>/state/issue-followup/` 的 schema v3，见
[Issue 状态目录说明](issue-followup.md#状态目录)。

## 工作流

1. 验证请求版本、channel、当前 GitHub Release、`.tmp/release/<version>/` 状态和相关
   asc run ID；对同一版本且本地、远端均匹配未发布 Draft 的普通 `draft` 调用，走只读
   校验分支并立即返回，不重建产物。
2. 创建新 Draft 前，按下方“内容决策”核查上一个版本 Tag 到本次冻结源码的完整提交范围，
   结合已合并 PR 与重要直接提交创建或更新 `changelog/<version>.md`（`PR` 与直接 commit
   链接必须绑定目标仓库且祖先可达本次冻结发布提交；无 PR 时至少包含一条已验证目标仓库
   直接提交）。正文使用简洁英文，保留有效作者、PR/commit 链接、New Contributors 和
   Full Changelog 范围。把选出的重点变化写成首个 Markdown 标题
   `# <emoji> <type>: <concise English summary>`，后续 changelog 从 `## What's Changed`
   开始；将文件提交到本地 `dev`，然后运行“验证 changelog”。
3. 运行“创建 Draft”。如果 Draft 已存在，验证并复用；只有用户明确要求替换时才运行
   “替换 Draft”。现有 Release 必须是 GitHub 最新条目、保持同一 channel 的 Draft、
   匹配本地和远程 Tag identity 以及本地发布状态，并且不在公开 appcast 中。
4. Draft 直接使用冻结的 changelog，并在创建后重新获取正文做一致性验证。GitHub Release
   标题必须恰好等于版本号，例如 `2.24.0`；不在 Release 标题中附加重点变化。复用旧
   Draft 时，若远端标题不是 `<version>`，先运行以下命令预览并将其规范化为 `<version>`
   （该命令仅修改标题，不编辑正文）：

   ```bash
   python3 .agents/skills/release-easydict/scripts/release_content.py apply \
     --repo tisfeng/Easydict \
     --version <version> \
     --notes changelog/<version>.md \
     --title <version> [--execute]
   ```
5. `draft` 报告经过验证的 Draft、changelog 路径和正文哈希后停止。
6. `publish` 或 `release` 运行“发布 Draft”。仓库脚本会在公开 Release 前校验远程 `origin`
   fetch/push URL、冻结的 appcast 签名与预期公钥、Release 标题/正文和 API 资产元数据与
   digest，并在隔离 worktree 中对最新本地 `dev`、`origin/dev` 与冻结 `appcast` 提交做
   merge 预检；公开 Release 后验证匿名下载端点的状态、长度、类型、ZIP/DMG Range 和
   checksum 内容，并复核 API 资产。全部通过后，含冻结 appcast 的集成结果才会安全更新本地
   `dev`，再使用 lease 原子更新远程引用。最终公开 appcast 的目标版本、构建、channel、
   release notes、description、下载 URL、长度和签名必须与冻结候选一致。
7. 远程验证成功后，发布入口接续[发布收尾](issue-followup.md#发布收尾)，完成 Issue 和 PR
   通知，保存报告并清理归档。待补决策或中断时用同一 run ID 恢复。

归档复用长期发布缓存。依赖预热、Release CAS 和归档回退见
[发布维护指南](../../../../docs/releases/easydict.md#状态日志与恢复)。Sparkle 文件签名与公证上传配置见
[发布前准备](../../../../docs/releases/easydict.md#发布前准备)。

## 未发布 Draft 的说明修订

用户明确要求补全或修订已有 Draft 说明时，可以只修订说明，不必替换安装包或重建源码。
这不同于 `--replace-draft`；`sync-notes` 仍只用于已发布版本，不用于此路径。

1. 确认目标仍为预期版本、渠道的 Draft，没有正在运行的发布流程或 publish 集成状态；
   核对本地和远程 Tag identity、临时分支与 `draft-refs.env`，并保存原 Draft、ETag、附件 digest、
   canonical notes、候选 appcast 和冻结状态备份。
2. 按原冻结版本范围修订 canonical notes，生成并审查仅更新目标 `<description>` 的 appcast；
   保留版本、构建、channel、签名、下载 URL、旧版本条目和全部安装包不变。
3. 在原隔离发布分支追加仅包含 changelog 与 appcast 的提交；以旧分支 head 为 lease，
   只向前推进临时发布分支。再次确认 Draft 身份和附件未变，仅在端点支持时采用 ETag 条件写入。
   端点已明确不支持条件写入时，不重复尝试；确认正文未变，紧邻写入重新获取并逐项核对原 Draft ID、
   版本、渠道、正文、附件和远端引用，再用 `gh release edit --notes-file` 仅更新正文；
   该回退不能提供服务器原子并发保护，写后必须立即复核，发生任何漂移即停止并报告。
   不移动 Tag，不更新远程 dev/main，不执行 publish/release 或 Issue 动作。
4. 将修订后的候选 appcast、`release-notes.json` 和 `draft-refs.env` 同步到可供后续 publish
   使用的一致状态。复核正文与 Markdown/HTML 哈希、临时分支及本地引用、Tag 和附件；
   保留审计备份和原 ASC run ID，不通过 resume 重做已完成阶段。

出现并发、身份漂移或部分失败时保留现场并报告准确阶段；依据备份和实际远端状态恢复，
不得循环覆盖远端或仅修改 GitHub 正文而留下过期的冻结哈希和 appcast。

## 已发布日志的独立同步

如果发布完成后人工修改了 `changelog/<version>.md`，不要重新运行 `resume`、`draft` 或
`publish`。这些动作分别用于恢复中断的 ASC 工作流、重建 Draft 和发布 Draft；它们不会
把发布后的日志修订当作新的构建发布。

先预览目标 Release 正文、`main`/`dev` 的 `appcast.xml` description 差异和本地分支状态：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh sync-notes <version>
```

确认预览内容后才执行远程同步：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh sync-notes <version> --execute
```

可选参数包括 `--repo <owner/repo>`、`--notes-file <path>` 和 `--state <path>`。工具固定
同步远程 `main`、远程 `dev` 以及本地 `main`/`dev`；默认读取 `changelog/<version>.md`。

该动作要求 Release 已公开且 Tag 与版本一致；不会修改 Draft、Tag、安装包、构建号、签名
或渠道。`--execute` 会持有版本锁与跨版本发布全局锁，要求当前 worktree 干净、本地 `dev`/
`main` 不领先对应远端分支（防止顺带推送未发布提交），全部基于已冻结的远端 `main`/
`dev` head 与对应 Git blob SHA-1（按 commit SHA 获取，不依赖本地 `dev`）构造仅更新
`<description>` 的提交并使用 `--force-with-lease` 原子推送两个远端分支。
GitHub REST Release 更新端点未声明支持条件写 `If-Match`，因此 Git 原子推送与 GitHub
Release 正文 `PATCH`（通过 Release ID 执行且在写前、写后立即按 ID 核对正文哈希、版本与
渠道）是两次独立的远端写操作，并非跨服务原子事务。首次预览会在本地 `.tmp/release/<version>/state/notes-sync.json`
排他初始化预检日志；若目录中已存在未完成或已完成的执行 journal，则预览保留原 journal
而不覆盖（并在输出中提示）；任一步骤失败或本地检出在远端推送后发生变动时保留 journal
并分类各目标为已应用、未应用或漂移，同一命令重新运行会跳过已一致目标，并只允许改变
目标版本 item 的 `<description>`。

## 内容决策

- Changelog 面向最终用户，说明值得关注的功能、界面和重要问题修复；它不是 Git 提交清单。
  完整版本提交范围只用于检查遗漏，不意味着其中每个提交都应成为日志条目。
- 人工 PR 通常收录，保留作者、PR 链接、New Contributors 和 Full Changelog；机器人 PR 继续按
  统一过滤策略排除。纯格式、内部重构、发布维护、生成资源等意义不大的维护 PR 可以省略。
- 直接提交仅在带来实质性的用户可见变化时收录，例如新增常用能力、修复崩溃或阻断主要流程的
  缺陷，以及显著的性能或体验改善。是否涉及 UI、是否属于 `fix` 或 `perf` 都不能单独作为收录依据。
  小幅间距调整、局部交互修补、内部调度和格式整理默认省略。
- 直接提交若只是补齐已收录功能的细节，默认不单列。细节会影响用户对主要功能的理解或用法时，
  可以并入对应条目。比如已收录 LaTeX 渲染时，选中公式后复制 TeX 的修补无需单列。设置页模型
  输入框与获取按钮之间的小幅间距调整直接省略。
- 检查上一个版本 Tag 到本次发布源码的完整范围，将提交与已合并 PR 对应，结合实际 diff 和最终
  行为核查遗漏。已有 Draft 的说明修订使用冻结版本提交，不收录此后新增的 dev 变更。
  PR 已覆盖的内部提交不重复列出；符合上述门槛的直接提交保留作者并附完整 commit 链接。
- 按最终用户行为合并同类变化；被撤回或被后续方案完全替代的中间实现不单列。
  用简洁英文写用户能理解的结果，避免把内部实现术语直接放进日志；PR 标题与 diff 不符时以实际变更为准。
- 完成前检查每条直接提交是否满足收录门槛，并记录收录或合并依据，以及存在疑问的排除项；
  链接与哈希校验不能代替内容筛选和完整性检查。
- Draft 阶段不评论 Issue/PR、不关闭 Issue、不推送 `main` 的 appcast；只有正式 Release
  远程验证成功后才执行 Issue 和无关联人工 PR 通知。PR 通知只发表评论，不关闭 PR。
- 按对最终用户的实际影响选出一项最重要的变化。新功能和缺陷修复按同一标准比较，标题写用户
  获得的能力或解决的问题。安全修复要有明确的应用用户影响，才能作为首标题候选。
  文档、生成资源、常规依赖更新和内部重构等维护项只在没有用户可见变化时作为首标题候选。
- GitHub Release 标题只使用 `<version>`，例如 `2.24.0`。
- changelog 首标题使用 `# <emoji> <type>: <concise English summary>`，通常采用 `✨ feat`、
  `🐞 fix`、`🔒 security`、`🚀 perf` 或 `🔧 chore`；它是正文的一部分，Release 正文仍须与
  canonical changelog 完全一致。

## 命令选择规则

- 验证 changelog 后才能创建 Draft；新建或复用 Draft 均须保证 Release 标题严格等于版本号
  `<version>`（规范化前须先预览再加 `--execute`）。
- 普通 Draft 可以复用兼容的 Release 编译缓存；只有用户明确要求 clean build 时才传
  `--force-clean`。它只适用于 `prepare`、`draft` 和 `release`，不降低后续验证要求。
  `--build-number` 只允许用于 `prepare`、`draft` 和 `release`（不得传入 `publish`）。
- 只有用户明确要求废弃并重建当前最新 Draft 时才传 `--replace-draft`；不得同时传
  `--build-number`。新 Draft 必须从已同步并提交的本地 `dev` 及其中的 changelog 创建，
  不复制旧 Draft 正文或 Issue 状态。
- 替换 Draft 失败后，只能使用输出的 run ID 执行 Release `resume`，不得启动新的替换。
- `--dry-run` 演练与正式触发一样会在 `.tmp/release/asc/` 写入隔离的运行时 workflow
  副本及启动清单，不会改写工作区文件或触发远端发布。
- `publish` 必须使用 Draft 创建时的 channel。Skill 的 `release` 依次编排 `draft` 和
  `publish`，不得绕过两阶段的检查与人工边界。

## 失败与恢复

- changelog 缺失、未提交、哈希漂移、渲染器版本不匹配或远端正文不一致时停止；已经
  创建的 GitHub Release 保持 Draft 状态。
- 源码同步 `dev-sync` 冲突时保留确定性 worktree `.tmp/release/<version>/dev-sync` 与
  `state/dev-sync.env`；在其中解决并提交冲突后直接执行 `release-easydict.sh resume <run-id>`
  即可继续（验证两端基线与最新远端历史后才推进）。
- 公证提交或轮询中断（或 `Invalid`/`Rejected`）时，先通过 `state/notarization-<kind>.json` 与
  `.tmp/release/<version>/notary/` 内按 attempt、源身份与随机 nonce 命名的未 staple 制品校验路径、
  归属与 SHA-256（每次至多触发一次 `submit`，不基于 stderr 猜测重传）；结果未知时仅查一次 `list`
  以确认单一远端提交，无法确认时保留 `submitting` 状态 fail-closed 并停止；若先前公证已被 Apple 拒绝，保留原终态（缺失日志时自动按原 ID 补抓）并停止；
  DMG 复用 `Accepted` 结果时亦须核验 `final_artifact_sha256`，否则从已验摘要的未 staple 原件重新
  staple 并替换。工具链升级改变 `tooling_sha256` 后，历史未完成 run 在 `resume` 时会被拒绝，升级前应先完结在途运行。
- Publish merge 冲突、本地 `dev` checkout 不干净或 lease 竞态失败时，保留集成 worktree
  和 `state/publish-git.env`；解决根因后使用原 asc run ID 恢复（仅当工具链/workflow/attempt
  清单一致时允许继续）。
- `--replace-draft` 构建或公证失败时，不修改旧的远程 Draft 和 Tag。后续切换失败时保留
  本地回滚数据；验证成功后删除该临时备份。未完成的替换只使用 asc run ID 恢复。
- 发布失败时不执行 Issue 动作，并使用 asc run ID 恢复。若 GitHub Release 已公开但公开资产
  验收失败，保留旧的公开 appcast 与远程 `dev`/`main`，修复或等待 GitHub/CDN 收敛后恢复
  同一运行，不重新开始发布。
- Draft 成功只表示临时发布分支、版本 Tag、冻结的 appcast 提交和 GitHub Draft 已就绪，
  不代表 `dev` 或 `main` 已更新。
- Issue 跟进或归档清理中断时，按[发布收尾](issue-followup.md#发布收尾)恢复同一运行。


评论幂等性、只关闭当前开放 Issue、固定报告格式和 Issue 决策验证由 Issue 跟进 reference
定义，并由 `.agents/skills/release-easydict/scripts/release_issues.py` 强制执行。
