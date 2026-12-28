# Release 生命周期契约

主入口 `.agents/skills/release-easydict/scripts/release-easydict.sh` 统一封装本地鉴权初始化、进程内工作流调度（`.tmp/release/<version>/state.json`）、Xcode 归档/导出、双公证（App 与 DMG）以及并发 ZIP/Appcast 校验。

## 凭据与运行前检查

草稿审阅只需 Git、Python 和已登录且有仓库写权限的 gh。构建前确认 [维护指南](release-architecture.md#凭据与环境初始化) 中的凭据（`gh auth status`、`ASC_CONFIG_PATH`/`EASYDICT_RELEASE_ASC_CONFIG` 与 `SPARKLE_PRIVATE_KEY_FILE`）可用，且 `release-auth.sh` 兼容 macOS 原生 Bash 3.2+ `source`。

## 渠道与版本规则

- 支持 `--channel beta|stable`（默认 `beta`）。
- 仅在用户明确要求正式版/稳定版时传 `--channel stable`；版本号 `x.y.z` 必须严格高于远端已发布的最新同渠道或全量版本。
- `--build-number N` 仅允许在 `prepare` 和 `release` 中指定正整数。审阅阶段不分配 Build 号。
- 审阅稿可原位编辑。已带附件的旧稿仅在明确要求重建时使用 `replace-draft`，先核实全局锁和旧稿身份。

## 同版本转正

- `release-easydict.sh promote <version> [--dry-run]` 只适用于最新公开版本。已转正时执行同样的验证，跳过已经完成的写入。新版本的递增规则不适用于该命令。
- 仅需 Git、GitHub 访问和验签环境。冻结两个分支、带注释的 Tag 和 Release 身份，下载现有三个附件，核对哈希、构建号、签名、公钥和双语日志。无须 Apple、公证、Sentry 或 Sparkle 私钥。
- 使用独立临时索引在两个分支各自的远端基线上生成仅去掉 Beta 渠道的提交，核对旧引用后原子快进。保留本地分支和工作树。按 Release ID 更新正式版和 Latest，回读身份、原附件和客户端公开更新源，缓存尚未收敛时禁止通知。报告远端返回的保护规则豁免。
- 转正进度保存在 `.tmp/release/runs/<run-id>.json`，按 `resume <run-id>` 重新核验并补齐缺项。出现版本、Tag、分支或附件漂移时先调查，不覆盖他人改动。完成后保留回执和逐帖结果。
- 新 Beta 发布自动转正上一版时沿用新 Beta 构建中已验证的更新源，复用 GitHub 转正和逐帖跟进流程，无需把旧版本作为最新 Beta 再次执行独立转正。

## 内容决策

1. 查看 `origin/main..origin/dev` 范围内的已合并 PR（排除自动化机器人如 `dependabot[bot]`、`github-actions[bot]`）及直接进 `dev` 的功能提交，逐一核对标题、Issue 关联、影响面与提交证据。
2. `docs/changelog/<version>.md` 使用单文件中英文双语分区（`<!-- release-notes:en:start/end -->` 先英文、后 `---`、`<!-- release-notes:zh:start/end -->` 中文，可选末尾 `<!-- release-notes:shared:start/end -->` 共用截图），两侧保留对应 PR/commit 链接，中文使用「由 @作者 贡献于」（`* Title by @author in [#123](https://github.com/tisfeng/Easydict/pull/123)`），结尾须附 `**Full Changelog**: ...`。
3. 按[正文结构](../../../../docs/changelog/README.md#正文结构)筛选主次和近期回顾，核实新贡献者的首个合并记录。按[标题格式](#标题格式)选择一项核心变化，核对中英文首标题。GitHub Release 名称只用版本号。
4. 严禁虚构、省略重要 PR、臆造贡献者、混用或手动编写不规范链接；`publish` / `draft` 预检强制双语结构完整性与 `docs/changelog/<version>.md` SHA-256 锁定校验，并为 Sparkle appcast 生成 `en`、`zh-Hans`、`zh-Hant` 三个 `<description xml:lang="...">` 节点。

双语日志由脚本在 Sparkle 预览、发布与 `sync-notes` 时自动添加当前版本的 GitHub 发布页链接。
链接用 ` · ` 接在末行的 `**Full Changelog**:` 或 `**完整更新日志**：` 后，缺少该行时在共享截图前独立成段。
不要在 Markdown 中手写此入口，GitHub Release 正文保持原样。核对三个语言节点各含一次目标链接。

## 标题格式

优先采用用户指定的重点，否则选对用户影响最大的一项变化。中英文标题须概括同一件事，其余变化留在正文。只有能明确说明对用户影响的安全修复才作为标题候选。

按[双语模板](../../../../docs/changelog/README.md#文件约定)编写。英文和中文区块的首个非空行各写唯一的一级标题，使用下表同一行的前缀和简短摘要。英文冒号后留一个空格，中文全角冒号后直接写摘要。共享区块不写一级标题。

| 英文 | 中文 |
| --- | --- |
| `# ✨ feat: add Antigravity CLI translation` | `# ✨ 新功能：新增 Antigravity CLI 翻译` |
| `# 🐞 fix: <summary>` | `# 🐞 修复：<摘要>` |
| `# 🔒 security: <summary>` | `# 🔒 安全：<摘要>` |
| `# 🚀 perf: <summary>` | `# 🚀 性能：<摘要>` |
| `# 🔧 chore: <summary>` | `# 🔧 维护：<摘要>` |

提交前在仓库根目录运行 `python3 .agents/skills/release-easydict/scripts/release_notes.py validate --file docs/changelog/<version>.md --version <version> --require-bilingual`。预检校验格式，编写者核对选题和语义。

## 发布截图

- 根据标题和用户实际操作判断。主功能涉及界面、查询、翻译、OCR 或其他可见结果时，必须展示真实使用效果。新增翻译服务应同时看见服务名、原文和译文，不能只展示设置页。可见修复优先展示恢复后的结果。纯后台、性能、崩溃等没有可展示界面时说明原因即可。
- 通常一张，确需对照时两张。先核对关联 PR 的实测图、最终界面和隐私信息，不适用时按[界面验证与截图](../../../../docs/agents/build-and-test.md#界面验证与截图)重新实测。应配图却缺图时，暂停发布并说明原因，只有用户明确同意才省略。
- 仅在双语日志末尾的 shared 区写一次 HTML `<img>`，使用公开 HTTPS 地址、描述性 alt、适当宽度和 `max-width: 100%; height: auto;`，附双语图注，断图时正文仍能独立阅读。参照 [2.28.1](../../../../docs/changelog/2.28.1.md)。不要使用 Markdown 图片语法。
- 创建草稿、发布或同步前，匿名 GET 检查最终返回 200、图片类型及可解码内容。人工核对截图与标题对应，报告数量和来源或免图依据。预览并回读 GitHub 正文及 Sparkle 三种语言，每张图在正文和各语言各出现一次，窄窗口不溢出。

公开附件检查须区分 GitHub API 元数据和重定向后的 HTTP 响应。仅 SHA256SUMS.txt 下载允许纯文本或 application/octet-stream，仍核对 200、长度与本地产物逐字节一致。API 类型、安装包 Range 与 appcast 类型检查保持严格。

## 生命周期命令

- **本地预检与构件验证**：`release-easydict.sh prepare <version> [--channel beta|stable] [--build-number N] [--force-clean] [--dry-run]`
  完成环境预检、worktree 准备、版本更新、Archive/Export、App 公证与装订、并发打包 Sparkle ZIP + DMG 制作/公证/装订、生成候选 `appcast.xml`，并对 `.app` / `.dmg` / `.zip` / `SHA256SUMS.txt` / `appcast.xml` 执行 5 路并发本地校验。
- **创建或更新审阅稿**：`release-easydict.sh draft <version> [--channel beta|stable] [--dry-run]`
  从当前 HEAD 读取已提交的日志。校验来源、章节、贡献和历史版本，创建或原位更新无附件草稿。回读 ID、正文和渠道后返回链接并退出。重复运行恢复中断的审阅，不修改工程版本、创建构建工作树、归档、公证、上传附件或推送引用。审阅记录在共享锁目录的 `review-<version>.json`，独立于构建状态。
- **重建旧版带附件草稿**：`release-easydict.sh replace-draft <version> [--channel beta|stable]`。仅专项授权可用。先冻结旧稿并验证新产物，再替换旧稿及附件。
- **正式发布与收尾**：`release-easydict.sh publish <version> [--channel beta|stable] [--dry-run]`
  有审阅记录时，先复核本地 dev 文件树、远端基线、草稿 ID 和正文，再按完整发布流程构建、公证、校验、原子推送隔离分支与 Tag、补传并验证附件。已完成的旧版附件草稿复用原产物。检查 `origin/dev`、`origin/main` 与 `origin/release/sync-<ver>` 基线未漂移、同步更新 `dev` 与 `main` 集成提交、公开 GitHub Release 并并发校验资产直链 `206`/完整性、推送引用与远端 `appcast.xml` 收敛（发布 `beta` 时若存在已公开的上一版 beta 则同步去掉其 prerelease 标记），远程验证通过后执行 [Sentry 符号上传](release-architecture.md#耗时与网络)，再完成 `issue-followup` 与清理。
- **全流程发布**：`release-easydict.sh release <version> ...` 仅用于直接发布，完成构建、草稿与附件校验、公开发布、跟进及清理。
- **断点恢复**：`release-easydict.sh resume <run-id> [--dry-run]` 依据 `.tmp/release/runs/<run-id>.json` 与 `.tmp/release/<version>/state.json` 核对运行 ID、仓库、分支和启动参数，只恢复同版本当前任务。旧版 `draft` 禁止自动恢复到构建阶段。已创建的无附件稿先用 `draft` 核对原 ID 和正文，确认后用 `publish`。旧记录缺少运行身份时保留现场，不能借用新任务的进度。

## 已发布日志的独立同步

已发布版本只需修订 `docs/changelog/<version>.md` 文案时：先保证工作树干净并推送相关改动到 `origin/dev` 与 `origin/main`（或通过 `--notes-file PATH` 指定文件），运行 `sync-notes <version>` 预览将变更的 GitHub Release 正文、远端 `appcast.xml` `<description>` 与本地分支提交，确认无误后运行 `sync-notes <version> --execute`。同步前后核对发布 ID、渠道、正文与两个分支，未完成的发布会阻止同步。中断后用相同输入重试。若检测到并发修改，先对照共享锁目录的 `sync-notes-<version>.json`、远端正文和分支，确认保留哪些编辑后再归档记录并重新预览。

## Git 与状态边界

- 若 `sync-notes` 在不同父提交上写入相同更新源，允许仅在隔离发布源中合入 `origin/main`。两分支须有共同祖先，`main` 独有历史须为线性且只改动 `appcast.xml`，两端该文件须为内容相同的普通文件（模式 `100644`）。其他分叉仍停止。此路径不快进本地 `dev`，创建 Draft 不推送 `dev` 或 `main`。正式发布仍须检查分支规则和冻结引用。

- `state.json`、工作流运行记录 `.tmp/release/runs/<run-id>.json`、`completion/<run-id>.json`、隔离 worktree（`worktree`、`dev-sync`、`publish-integration`、`publish-main-integration`）以及共享增量构建缓存 `.tmp/release/cache` 均位于 `.gitignore` 忽略目录 `.tmp/release/` 下。
- 对外发布阻塞失败一律 fail-closed（存在脏工作树、远端 ref 漂移、Draft 校验不一致、公证或直链校验失败时立即中止，保留状态供排障或 `resume`）。
- 发布前、推送前和最终验证时核对草稿 Tag 对象与指向提交。发布时只推送主分支和开发分支，临时发布分支漂移时停止，禁止回退。
- 仅当运行记录、版本状态与完成凭据匹配时才能清理指定版本：`release-easydict.sh cleanup <version> [--execute]`（有脏 worktree 或活动锁时拒绝清理；缓存 `.tmp/release/cache` 保留）。
