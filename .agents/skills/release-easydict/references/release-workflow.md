# Release 生命周期执行契约

执行 `draft`、`publish`、`release` 或 Release `resume` 时读取本文档，定义 Agent 必须遵守的决策、外部写入与恢复契约（脚本内部参数与校验由 `scripts/release.py` 及 `scripts/release_pkg/` 强制执行）。

## 本机 ASC 认证

运行前按[App Store Connect API 账号配置](../../../../docs/releases/easydict.md#app-store-connect-api-账号)准备仓库外凭据并用子 Shell 验证（`scripts/release-auth.sh`）；配置无效直接停止，不改用交互式钥匙串认证，也不为诊断认证而自动启动 Draft。

## Git 与状态边界

- `draft` 只推送指向 appcast 提交的[发布同步分支](../../git-commit/references/branch-naming.md)和版本 Tag，不得直推 `origin/dev` 或 `origin/main`。
- `publish` 在公开 Release 前于隔离 worktree 完成 merge 预检；公开后须验证 GitHub API 资产 digest 与匿名公开 ZIP/DMG/checksum，全部通过才用 `--force-with-lease` 更新远程 `dev`、`main` 与临时分支（随后删除临时分支并快进本地 `dev`）。
- 并发锁与状态分别保存在 `.tmp/release/locks/`（`flock`）与 `.tmp/release/<version>/state/`（如 `release-notes.json`，记录 Markdown SHA-256、渲染器标识、HTML 摘要及多语种哈希）；Publish 失败只用原 run ID 恢复，不手工 rebase 或强推。Issue 状态目录见 [issue-followup.md#状态目录](issue-followup.md#状态目录)。

## 工作流

1. 校验版本、channel、当前 Release 与本地状态；同一版本且匹配未发布 Draft 的普通 `draft` 走只读复核并返回，不重建。
2. 新建 Draft 前按下方“内容决策”核查上一版本 Tag 到冻结源码的完整提交范围，编写先英文后中文的双语 `changelog/<version>.md`（结构见 `changelog/README.md`；英文首标题 `# <emoji> <type>: <concise English summary>` 接 `## What's Changed`，中文首标题 `# <emoji> <中文类型>：<简洁中文摘要>` 接 `## 更新内容`），提交到本地 `dev` 并通过校验。
3. 创建或按契约复用 Draft（仅用户明确要求才用 `--replace-draft`）。GitHub Release 标题必须严格等于 `<version>`；复用旧 Draft 若标题不符，先预览再 `--execute` 规范化（不改正文）：
   ```bash
   python3 .agents/skills/release-easydict/scripts/release_content.py apply \
     --repo tisfeng/Easydict --version <version> --notes changelog/<version>.md --title <version> [--execute]
   ```
4. `draft` 报告经过验证的 Draft、notes 路径和哈希后停止。
5. `publish` / `release` 验证公开 Release 与匿名资产、推进引用并进入[发布收尾](issue-followup.md#发布收尾)。缓存、CAS 与准备详情见[发布维护指南](../../../../docs/releases/easydict.md#状态日志与恢复)和[发布前准备](../../../../docs/releases/easydict.md#发布前准备)。

## 未发布 Draft 的说明修订

仅当用户明确要求补全/修订已有 Draft 说明时执行，不替换安装包或重建源码（区别于 `--replace-draft` 与已发布 `sync-notes`）：
1. 核对目标 Draft、Tag identity、`draft-refs.env` 且无在途发布，保存原 Draft/ETag/附件 digest/notes/appcast 备份。
2. 按原冻结提交范围修订 notes，仅更新目标 `<description>` 生成候选 appcast（版本、构建、签名、URL、旧条目与安装包均不变）。
3. 在原临时分支追加仅含 changelog 与 appcast 的提交并以 lease 推进；再次核对 Draft 身份与附件后更新正文（若端点不支持条件写 ETag，紧邻写入前后按 ID 核对全部字段，发生漂移即停；不移动 Tag，不改远程 `dev`/`main`）。
4. 同步 `release-notes.json` 与 `draft-refs.env` 哈希，保留审计备份与原 ASC run ID。发生漂移或部分失败时保留现场并报告准确阶段，禁止留下过期的冻结哈希与 appcast。

## 已发布日志的独立同步

仅在发布后人工修改了 `changelog/<version>.md` 时使用（不重跑 `resume`/`draft`/`publish`）：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh sync-notes <version>
./.agents/skills/release-easydict/scripts/release-easydict.sh sync-notes <version> --execute
```

要求 Release 已公开、Tag 一致、工作树干净且本地 `dev`/`main` 不领先远端（可选 `--repo`、`--notes-file`、`--state`）。Git 原子推送与 GitHub Release `PATCH` 是两次独立写操作；失败或漂移时保留 `.tmp/release/<version>/state/notes-sync.json`，重跑只跳过已一致目标且只改目标版本 `<description>`。

## 内容决策

- Changelog 面向最终用户，不罗列 Git 提交清单；核对上一 Tag 至冻结提交的完整范围（PR/commit 链接须属于目标仓库且可达该提交），以实际 diff 与最终行为为准。
- 人工 PR 通常收录（保留作者、PR 链接、New Contributors、Full Changelog；过滤机器人 PR，纯格式/内部重构/生成资源等可省略）；直接提交仅在带来实质用户可见变化（常用能力、崩溃/阻断修复、显著体验改善）时收录并附完整 commit 链接，小幅间距调整与已收录功能的补丁不单列。
- 合并同类变化、省略被撤回或替代的中间实现，用简洁英文与自然流畅的简体中文写用户可理解的结果（避免逐字机翻），中英文区块保留相同的有效作者与 PR/commit 链接集合并仅用 `---` 分隔（共用于中英文的截图/媒体可放在中文区块后的可选 `<!-- release-notes:shared:start/end -->` 区块中，GitHub 仅显示一次，Sparkle 各语言描述均自动附加）；完成前逐项核对直接提交的收录/排除依据。
- Sparkle 更新窗口按用户 macOS 系统环境语言自动选择 `<description xml:lang="...">`：简繁体中文环境显示中文区块（`zh-Hans` / `zh-Hant` 复用简体中文渲染结果），其他语言回退显示英文（`en`）；GitHub Release 页面直接显示完整“先英文、后中文”双语正文。
- Draft 选图优先展示本版最重要的用户可见变化，通常 0–2 张。优先复用与最终实现相符的 PR 实测截图，修复类通常选恢复后的结果。每张图提供描述所见结果的图注和替代文本，使用可匿名加载的 HTTPS 图片地址。
- Draft 验收确认 GitHub 双语正文只显示一份共享截图，Sparkle 当前语言的说明中图片清晰且适配更新窗口。保留完整文本说明，图片加载失败时仍可理解更新内容。
- Draft 阶段不评论/关闭 Issue/PR、不推 `main` appcast。
- 按对最终用户的实际影响选出最重要变化作为各区块首标题（英文 `# <emoji> <type>: <concise English summary>`、中文 `# <emoji> <中文类型>：<简洁中文摘要>`，如 `✨ feat` / `✨ 新功能`、`🐞 fix` / `🐞 修复`、`🔒 security` / `🔒 安全`、`🚀 perf` / `🚀 性能`、`🔧 chore` / `🔧 维护`）；安全修复需明确应用用户影响方作首标题候选。GitHub Release 标题只用 `<version>`。

## 命令选择规则

- 校验 changelog 后再创建 Draft；仅明确 clean build 时传 `--force-clean`（只用于 `prepare`/`draft`/`release`）；`--build-number` 同样不得传入 `publish`，且不得与 `--replace-draft` 同用。
- `--replace-draft` 须从已同步提交的本地 `dev` 创建，不继承旧正文/Issue 状态；失败后只用输出的 run ID 执行 `resume`，不得发起新替换。
- `--dry-run` 会在 `.tmp/release/asc/` 写隔离运行时副本，不改工作区或远端；`publish` 沿用 Draft channel；Skill 的 `release` 须经由 `draft` + `publish` 两阶段。

## 失败与恢复

- changelog 异常、哈希漂移或远端正文不一致时停止并保持 Draft；`dev-sync` 或 `publish` git 集成冲突时在对应保留 worktree 解决后用原 ASC run ID 恢复。
- 公证中断或被拒时由 `release_pkg/package_notary.py` 按 `state/notarization-<kind>.json` 与哈希核验恢复（绝不基于 stderr 猜测重传；升级发布脚本改变了 `tooling_sha256` 会拒绝旧未完成 run）。
- `--replace-draft` 构建/公证失败不改旧 Draft 与 Tag；切换失败保留回滚数据，仅用原 run ID 恢复。
- 发布失败不执行 Issue 动作；若 Release 已公开但公开资产验收失败，保留旧公开 appcast 与远程 `dev`/`main`，待收敛后用原 run ID 恢复。
- Draft 成功不代表 `dev`/`main` 已更新；Issue 跟进中断按[发布收尾](issue-followup.md#发布收尾)恢复。
