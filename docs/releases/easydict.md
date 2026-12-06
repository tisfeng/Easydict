# Easydict 发布与维护指南

本文是 Easydict 发布维护者的唯一开发者指南，覆盖本地环境、Apple 账号与签名凭据、
Git/GitHub 配置、发布模型、主要命令、恢复和发布工具维护。本文不保存真实密钥，也不替代
发布脚本的安全检查。

标准入口是 `release-easydict` Skill。只有在人工诊断、维护发布工具或需要单独执行底层阶段时，
才直接调用仓库脚本。除非明确指定 `stable`，发布默认使用 `beta` channel。

## 发布动作速查

在支持 Skills 的 Agent 中调用 `release-easydict`，并提供动作和版本号：

| 目的 | Skill 动作 | 结果 |
| --- | --- | --- |
| 创建 Draft 并停下检查 | `draft <version>` | 准备产物、创建并验证 GitHub Draft，不公开发布 |
| 替换同版本 Draft | `draft <version> --replace-draft` | 废弃符合条件的最新 Draft，并从最新本地 `dev` 重建 |
| 发布已有 Draft | `publish <version>` | 公开 Release、推广 appcast、验证远程状态并处理 Issue 跟进 |
| 完成整个发布 | `release <version>` | 依次执行 Skill 的 `draft` 和 `publish` |
| 恢复发布流程 | `resume <run-id>` | 只继续已有 `asc` 发布运行，不开始新的 Draft 或替换 |
| 预览已发布日志同步 | `sync-notes <version>` | 比较 changelog、Release 正文、`main`/`dev` appcast 和本地分支，不写远程 |
| 执行已发布日志同步 | `sync-notes <version> --execute` | 同步 Release 正文、远程 `main`/`dev` appcast 和本地分支 |
| 规划发布后 Issue 动作 | `issue-followup plan <version>` | 生成本地计划，不评论或关闭 Issue |
| 执行/恢复 Issue 动作 | `issue-followup apply\|resume <version>` | 通知并关闭符合策略的 Issue；PR 只评论、不关闭 |

Agent 执行契约与决策细则见 [Release 生命周期契约](../../.agents/skills/release-easydict/references/release-workflow.md)
与 [发布后 Issue 跟进契约](../../.agents/skills/release-easydict/references/issue-followup.md)。

底层脚本的统一入口是：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh <action> <version> [options]
```

| 目的 | 命令 | 外部写入 |
| --- | --- | --- |
| 只预览工作流 | `release-easydict.sh release <version> --dry-run` | 无 |
| 只准备本地产物 | `release-easydict.sh prepare <version>` | Apple 公证请求；不写 Git/GitHub |
| 创建 Draft 并停止 | `release-easydict.sh draft <version>` | 临时发布分支、版本 Tag、GitHub Draft |
| 发布已验证 Draft | `release-easydict.sh publish <version>` | GitHub Release、appcast、远程分支 |
| 一次完成底层工作流 | `release-easydict.sh release <version>` | 包含 Draft 和 Publish 的全部写入 |
| 恢复中断的工作流 | `release-easydict.sh resume <run-id>` | 继续原运行，不能替代新的 Draft 或 Publish |

表中命令省略了共同路径前缀 `./.agents/skills/release-easydict/scripts/`。常用参数：

- `--channel stable`：发布稳定版；分阶段执行时，`draft` 和 `publish` 必须使用相同 channel。
- `--build-number <value>`：指定构建号；必须高于公开 appcast 的最新构建号。
- `--force-clean`：在 `prepare`、`draft` 或 `release` 中强制 clean Archive；普通流程优先
  复用兼容的 Release DerivedData，增量 Archive 失败时自动 clean 重试。
- `--replace-draft`：仅用于明确替换当前最新 Draft，不能与 `--build-number` 同用。
- `--dry-run`：只预览 `asc workflow`，不执行步骤。

## 发布架构与 Git 模型

发布由 `asc workflow` 编排，把构建、公证、打包、GitHub 和 Sparkle 拆成可恢复的检查点。
`dev` 仍是日常开发分支；流程只使用已提交的本地 `dev`，发布自动化自身的代码也必须已提交
并存在于合并后的历史中。

1. 记录当前 checkout；当前分支、暂存区和未提交修改保持不变。
2. 获取 `origin/dev`、`origin/main` 和各个 Tag。
3. 从本地 `dev` 创建 detached 同步 worktree，在其中 fast-forward 或合并 `origin/dev`；
   冲突时保留现场并停止。
4. 从同步后的源提交创建隔离的 `release/sync-<version>` worktree，并合并同步时的
   `origin/main`。
5. 验证并冻结 `changelog/<version>.md`，基于合并结果构建，并生成 Sparkle description。
6. Draft 阶段完成候选 appcast 和 beta predecessor transition，只原子推送
   `release/sync-<version>` 与带注释版本 Tag，不修改 `origin/dev` 或 `origin/main`。
7. Publish 前在另一个隔离 worktree（`publish-integration`）中预先合入最新本地 `dev`、
   `origin/dev` 和 Draft 阶段冻结的 appcast 提交；冲突必须在 GitHub Release 公开前解决。
8. Release 公开后，先验证 GitHub API 资产的唯一性、上传状态、大小、类型和 SHA-256 digest，
   再验证匿名下载端点的状态、长度、类型、ZIP/DMG Range 和 checksum 内容。
9. 公开资产通过后，再以最新 `local dev`、`origin/dev` 与冻结 appcast 提交更新本地 `dev`，
   然后使用 `--force-with-lease` 原子更新 `origin/dev`、`origin/main` 和临时发布分支
   （推进前还会复核远程 Tag 对象 OID 未漂移）。
10. 远程验证 GitHub 正文、公开 appcast 完整目标条目、资产、引用和冻结 changelog 后，删除远程
   `release/sync-<version>`。

这个模型保留本地 `dev` 上尚未推送的提交，同时吸收远程 `dev`，也能带回误合入 `main`
但尚未进入 `dev` 的更改。Draft 不污染主分支；Publish 使用 merge 保留版本提交、appcast
提交和后续开发提交的关系，不 rebase 已发布提交。当前 checkout 在其他分支时保持不变；
本地 `dev` 未被 checkout 时通过引用校验更新，被 checkout 时必须干净且只能 fast-forward。

如果同版本的旧尝试只留下干净、未进入远程发布阶段的临时 worktree，且远程没有版本 Tag，
新的 `prepare`、`draft` 或 `release` 会归档旧 worktree、状态和产物后，从最新本地 `dev`
重建。存在未提交修改、已推送 Tag 或远程发布状态时则保留现场并停止。

## 发布前准备

### 工具

Preflight 会检查 `asc`、`cmp`、`codesign`、`create-dmg`、`curl`、`ditto`、`gh`、`git`、
`hdiutil`、`plutil`、`python3`、`security`、`shasum`、`spctl`、`stat`、`xcodebuild`、
`xmllint`、`xcrun` 以及支持 `pkeyutl -rawin` 的 OpenSSL（用于对 appcast 中 `Easydict.zip` 的 Sparkle Ed25519 签名与 ZIP 内 `Info.plist` 公钥和系统最低版本做真实密码学验签；macOS 系统自带 `/usr/bin/openssl` 为 LibreSSL 且不支持 `-rawin`，需安装 Homebrew `openssl@3` 或通过 `OPENSSL_BIN` 指定兼容二进制）。
还需要 Sparkle 的 `generate_appcast`；脚本依次检查 `GENERATE_APPCAST`、`SPARKLE_BIN_DIR`、`PATH` 和 Xcode 已解析的 Sparkle 包产物。

安装固定的 Python 依赖并检查 GitHub 认证；ASC 认证按下方专用配置验证：

```bash
python3 -m pip install -r .agents/skills/release-easydict/scripts/requirements.txt
gh auth status
```

### `asc` CLI

[`asc`](https://github.com/rorkai/App-Store-Connect-CLI) 是 App Store Connect 的第三方命令行工具。Easydict 使用它完成认证检查、Xcode 版本和归档、公证，以及 `asc workflow` 发布工作流：

```bash
brew install asc
asc version
```

日常发布仍从 `release-easydict` Skill 进入；`--output json` 供脚本解析，`--output table` 供人工查看。

### App Store Connect API 账号

发布入口使用仓库外的专用文件配置，固定选择 `Easydict Release` profile。默认配置为
`~/.config/easydict/release/asc-config.json`；可用 `EASYDICT_RELEASE_ASC_CONFIG` 指定其他
绝对路径。Homebrew asc 的 ad-hoc 签名随升级变化，钥匙串对旧程序的授权可能无法继续
匹配新版；文件认证避免了这类 ASC API 凭据的重复授权。

当前发布认证 helper 要求团队 API key，同时提供 `Key ID` 和 `Issuer ID`。在 App Store
Connect 的 **Users and Access → Integrations → API** 创建 key，访问职能选择
**App 管理（App Manager）**，下载只能获取一次的 `.p8` 私钥。

首次配置时，把私钥复制到 Git 工作树之外的专用目录；目录必须由当前用户持有且权限为
`700`，配置和私钥必须由当前用户持有且权限为 `600`，文件不能是符号链接。以下命令中的
源路径和标识使用实际值替换，不要把私钥内容放入命令参数：

```bash
release_auth_dir="$HOME/.config/easydict/release"
install -d -m 700 "$release_auth_dir"
install -m 600 "/secure/path/AuthKey_<KEY_ID>.p8" "$release_auth_dir/AuthKey.p8"
ASC_CONFIG_PATH="$release_auth_dir/asc-config.json" \
asc auth login --bypass-keychain \
  --name "Easydict Release" \
  --key-id "<KEY_ID>" \
  --issuer-id "<ISSUER_ID>" \
  --private-key "$release_auth_dir/AuthKey.p8"
chmod 600 "$release_auth_dir/asc-config.json"
```

配置中的该 profile 必须包含 `key_id`、`issuer_id` 和绝对路径 `private_key_path`。
私钥采用本地文件权限保护，配置和私钥均不得写入仓库、发布日志或提交；不要为消除弹窗
而允许所有应用访问钥匙串凭据。

`prepare`、`draft`、`publish`、`release` 和 Release `resume` 的入口会先校验文件位置和
权限，再在发布进程树内设置 `ASC_CONFIG_PATH`、`ASC_PROFILE`、`ASC_BYPASS_KEYCHAIN=1`
和 `ASC_STRICT_AUTH=1`，并清除继承的 ASC API 凭据字段，避免混用其他认证来源。
缺失或不安全的配置会直接停止，不回退到钥匙串。全局 Shell 配置和普通 asc 调用保持原样；
`sync-notes`、Issue 跟进、cleanup 和帮助不加载这份认证配置。

在仓库根目录使用同一 helper 做只读诊断，子 Shell 结束后不会留下认证环境变量。
配置使用其他路径时，在子 Shell 内设置 `EASYDICT_RELEASE_ASC_CONFIG`：

```bash
(
  set -euo pipefail
  source .agents/skills/release-easydict/scripts/release-auth.sh
  configure_release_auth
  asc auth status --validate
  asc auth doctor
)
```

同一个 profile 用于 `asc xcode version view/edit`、`asc xcode archive` 以及
`asc notarization submit --output json` / `status` / `list` / `log`。认证通过只表示 API 可用；证书、Team ID 和
Sparkle key 仍由 preflight 独立验证。

### Developer ID 与 Team ID

默认值定义在 `.agents/skills/release-easydict/scripts/release-common.sh`：

```text
RELEASE_TEAM_ID=45Z6V4YD5U
RELEASE_SIGN_IDENTITY=Developer ID Application: Canglong Dai (45Z6V4YD5U)
```

`RELEASE_TEAM_ID` 必须与 `.agents/skills/release-easydict/assets/export-options.plist` 的
`teamID` 相同。证书及私钥应安装在当前 macOS 用户的 Keychain：

```bash
security find-identity -v -p codesigning
```

导出的 App 和 DMG 会检查 `TeamIdentifier`、签名 `Authority` 和安全时间戳。正常发布不需要
覆盖默认值；切换团队或证书时，环境变量、证书、构建签名和 export options 的 `teamID`
必须一起更新。不要把临时值写入共享 shell 配置，也不要提交证书或私钥。

### Sparkle Ed25519 密钥

Sparkle 的 Ed25519 密钥用于生成更新 ZIP 在 appcast 里的签名。从现有 Keychain 条目一次性导出，
发布时通过 `--ed-key-file` 使用仓库外的文件。默认路径为
`~/.config/easydict/release/sparkle-ed25519.key`。可通过 `SPARKLE_PRIVATE_KEY_FILE` 指定绝对路径。
文件与直接父目录必须由当前用户持有，权限分别为 `600` 和 `700`，文件必须是普通文件。

首次配置使用已解析的 Sparkle 发行工具。`generate_keys -x` 读取现有密钥，macOS 可能要求一次授权。
将示例的工具目录替换为当前 Sparkle 的 `bin` 目录：

```bash
(
  set -eu
  umask 077
  release_key_dir="$HOME/.config/easydict/release"
  install -d -m 700 "$release_key_dir"
  release_key="$release_key_dir/sparkle-ed25519.key"
  test ! -e "$release_key" && test ! -L "$release_key" || exit 1
  /path/to/Sparkle/bin/generate_keys --account ed25519 -x "$release_key"
  chmod 600 "$release_key"
)
```

用该文件对已有的原样更新 ZIP 签名，并与对应 appcast 的 `sparkle:edSignature` 核对。密钥文件
保留在受限目录。Preflight 在文件缺失或不符合权限要求时退出。

### 公证上传与 Sentry 符号

App 和 DMG 公证采用“提交与轮询分离”的状态机：每次先绑定当前 attempt 与源制品身份检查
`state/notarization-<kind>.json`，仅在首次上传或制品变化时创建 `.tmp/release/<version>/notary/`
下的唯一未 staple 制品（`Easydict-<version>-<attempt_id>-<source_hash8>-<nonce>-<kind>.<ext>`）并调用
`asc notarization submit --output json`（每次未确认上传至多提交一次，不基于 stderr 文本猜测自动重提），随后循环调用 `asc notarization status --output json`
（支持自定义轮询间隔、单次请求超时与瞬时轮询容错；提交结果未知时通过 `asc notarization list` 核对唯一匹配记录，仍无确认归属时保留 `status="submitting"` 并 fail-closed，绝不盲目重传）；一旦返回 `Invalid` 或 `Rejected`，立即 fail-fast 并尝试通过 `asc notarization log --fetch`
拉取诊断日志（若日志缺失，后续同条件检查会自动补抓）。
DMG 在 `.dmg` 暂存副本完成 staple、签名和票据验证后再原子写入 `artifacts/Easydict.dmg` 并记录
`final_artifact_sha256`，保留原未 staple 文件以便中途断点恢复或重验不一致时重建。ASC 的 S3 上传默认对
`notary-submissions-prod.s3.us-west-2.amazonaws.com`
直连，并保留原进程的代理排除列表。通过 `EASYDICT_NOTARY_DIRECT_HOST` 可指定其他主机，设为空字符串时
沿用原网络路径。上传超时默认 `15m`，可通过 `ASC_UPLOAD_TIMEOUT` 覆盖；总轮询等待时限默认
`3600` 秒（可通过 `EASYDICT_NOTARY_TIMEOUT_SECONDS`、`EASYDICT_NOTARY_POLL_INTERVAL` 调整）。

Release 构建阶段的 Sentry 调试符号上传由 Xcode `Upload Debug Symbols to Sentry` Build Phase
独立执行，不作为 `release-easydict` 工作流阶段。该脚本在非 Release 配置、`EASYDICT_SKIP_SENTRY_UPLOAD=YES`
（本地基准测试可用）、缺少 `sentry-cli` 或未配置 Sentry 凭据时跳过并返回 `0`。实际上传时默认对
`sentry.io` 及子域直连并保留原代理排除列表，可用 `EASYDICT_SENTRY_DIRECT_HOSTS` 覆盖，设为空字符串时
沿用原网络路径。上传失败保持非阻塞告警；若需手动补传，可在本地清理前用 `sentry-cli debug-files upload`
上传该版本归档中的 dSYM。

### GitHub CLI 与 Git 远程

GitHub Release 和 API 查询使用当前 `gh` 会话；Tag、临时发布分支和 appcast/分支推送使用
Git remote 自己的 SSH 或 HTTPS 凭据。这两者与 Apple API 账号互相独立。Release 目标默认
是 `tisfeng/Easydict`，正常发布无需修改仓库配置。

## 完整发布流程

### 1. 准备 changelog

`changelog/<version>.md` 是 GitHub Release 正文和 Sparkle 更新说明的唯一 Markdown 来源。
准备内容时，按[Release 内容决策](../../.agents/skills/release-easydict/references/release-workflow.md#内容决策)
核查完整版本提交范围并筛选条目。
先校验，再把它提交到本地 `dev`：

```bash
python3 .agents/skills/release-easydict/scripts/release_notes.py validate \
  --file changelog/<version>.md \
  --version <version>
```

GitHub Release 标题只使用 `<version>`，不写入 changelog；发布开始后，正文和渲染结果的
SHA-256 会被冻结。Agent 编排内容决策与 Draft 说明修订细则见
[Release 生命周期契约](../../.agents/skills/release-easydict/references/release-workflow.md)。

### 2. 预览或准备产物

只预览准确的检查点：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh release <version> --dry-run
```

只构建、签名、公证、打包、生成候选 appcast 并完成本地验证：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh prepare <version>
```

`prepare` 使用隔离的 release worktree 和长期 build cache，不修改远程 `dev` 或 `main`。

### 3. 创建 Draft

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh draft <version> \
  --channel beta
```

Draft 阶段冻结并提交候选 appcast，推送临时分支和版本 Tag，然后创建、验证 GitHub Draft；
不会公开 Release、更新主分支，也不会评论或关闭 Issue。

只有明确要废弃并重建页面最新、同版本、同 channel 且尚未进入公开 appcast 的 Draft 时，
才使用：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh draft <version> --replace-draft
```

流程会冻结旧 Draft ID 和 Tag OID，保存旧 GitHub JSON 和本地状态，把构建号设置为旧 Draft、
当前工程和公开 appcast 三者最大值加一。新产物通过签名、公证和本地验证前，旧远程状态保持
不变；切换前还会重新验证 Draft、临时分支和 Tag 未被并发修改。失败后使用输出的 run ID
执行 `resume`，不要再次开始替换或递增构建号。

### 4. 检查并发布

人工确认 Draft 标题、正文、附件、channel 和 changelog 后：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh publish <version> \
  --channel beta
```

Publish 先在隔离集成 worktree 中预检并合入最新本地 `dev`、`origin/dev` 与冻结 appcast 提交，
检查标题、正文、附件 digest 与 appcast Sparkle 签名后再公开 GitHub Release。ZIP、DMG 和 checksum 的 GitHub API 元数据与匿名下载契约全部通过后，再安全更新本地 `dev` 并原子推进远程 `dev`、`main` 与临时发布分支；随后完整比对公开 appcast 目标条目并清理临时分支。稳定版必须在创建和发布 Draft 时都传入 `--channel stable`。

### 5. beta 轮换

发布新 beta 时，Publish 会把 feed 中排在当前版本之后的第一条 beta 提升为 stable。例如
发布 2.22.0 beta 时，2.22.0 保留 `sparkle:channel=beta` 且 GitHub Release 保持 prerelease；
2.21.0 移除 Sparkle channel，对应 Release 也移除 prerelease。

上一 beta 在修改任何公开状态前冻结到
`.tmp/release/<version>/state/channel-transition.env`，因此 `resume` 不会根据后来变化的 feed
重新选择。没有上一 beta 时安全跳过；stable 发布不执行轮换。

### 6. 发布后 Issue 跟进

Release 远程验证成功后，发布入口继续处理 Issue、PR 通知和归档清理。详细流程与异常恢复见
[发布收尾](../../.agents/skills/release-easydict/references/issue-followup.md#发布收尾)。

### 7. 修订已发布日志

发布完成后只修改 `changelog/<version>.md` 时，使用 `sync-notes`（先预览、确认后加 `--execute`），不重新运行 `resume`、`draft` 或 `publish`；参数与并发边界见
[已发布日志的独立同步](../../.agents/skills/release-easydict/references/release-workflow.md#已发布日志的独立同步)：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh sync-notes <version>
./.agents/skills/release-easydict/scripts/release-easydict.sh sync-notes <version> --execute
```

## 状态、日志与恢复

失败时先保存终端给出的 run ID 和路径，不要手工 rebase、强推或删除现场。修复根因后执行：

```bash
./.agents/skills/release-easydict/scripts/release-easydict.sh resume <run-id>
```

主要位置：

- `.tmp/release/locks/`：基于内核 `fcntl.flock` 的持久化互斥锁与诊断 owner 元数据
  （`<version>.lock`、`<version>.stage.lock`、`publish-global.lock`、`build-cache.lock`
  以及 `active-publication.json`）；
- `.tmp/release/<version>/attempt.env`：当前版本代际的独立 `RELEASE_ATTEMPT_ID`（位于 `state/` 外，替换 Draft 归档旧状态时不丢失）；
- `.tmp/release/<version>/state/`：版本、正文、构建（含 `cas-metrics.json`）、公证（`notarization-app.json`、`notarization-dmg.json`）、Draft、`dev-sync`、`published-release`、Publish 和恢复状态；
- `.tmp/release/<version>/notary/`：带唯一 attempt 标识的未 staple 公证上传副本（供断点恢复复用）；
- `.tmp/release/<version>/tools/sparkle/`：归档阶段从缓存复制的版本隔离 Sparkle CLI 副本；
- `.tmp/release/<version>/state/publish-git.env`：Publish 的 Git 集成状态；
- `.tmp/release/<version>/state/issue-followup/`：Issue 候选、决策、计划、汇总和动作状态；
- `.tmp/release/<version>/logs/workflow-<run-id>.json`：`asc` 机器可读结果；
- `.tmp/release/<version>/logs/workflow-<run-id>.log`：完整工作流日志；
- `.tmp/release/<version>/logs/` 中的步骤日志：签名、公证诊断 JSON、Archive（按 `archive-<mode>` 独立分档）、Gatekeeper、DMG 和导出等高噪声输出；
- `.tmp/release/asc/runs/`：`asc` 原始运行状态；
- `.tmp/release/asc/manifests/` 与 `asc/asc-workflow-<version>-*.json`：每次启动的不可变工作流与工具链指纹清单（供 `resume` 校验防漂移；升级发布脚本会使此前尚未完成的旧 run 在 `resume` 时被 `tooling_sha256` 安全拦截）；
- `.tmp/release/asc/completion/`：保留审计细节、`build_metrics` 与清理结果的完成记录；
- `.tmp/release/cache/worktree`：只用于本地 Archive 的长期构建 worktree。

终端只展示人类可读进度、摘要和错误。高噪声命令失败时会给出日志路径和末尾内容。成功发布
会清理隔离的 release worktree；远程临时分支仅在完整远程验证后删除。替换 Draft 成功后还会
清理旧 Draft 的本地备份，失败则保留用于诊断和恢复。

发布收尾将审计证据保存进完成记录后，自动清理版本归档与对应运行清单。手动检查可运行
`release-easydict.sh cleanup <version>`（即使同版本稍晚存在失败 run 记录，也不会阻塞
已验真发布的清理）。完成记录保留在 `.tmp/release/asc/completion/`，跨版本缓存保留在
`.tmp/release/cache/`。

长期构建 worktree 使用 `schema=2` 的紧凑 Release DerivedData fingerprint（共享有效 Archive
参数、Xcode/SDK 与 SDK build 版本、归一化 `project.pbxproj`、`Package.resolved`、workspace/scheme、
`Easydict.xcconfig`、全部 Pods Release 目标配置与脚本及 `#include` 树；不再因修订发布编排脚本而冷清缓存），
且禁止外部 `XCODE_XCCONFIG_FILE` / `TOOLCHAINS` 覆盖并要求 Pods 在用时 `Podfile.lock` 与 `Pods/Manifest.lock`
同时存在且一致。兼容缓存会被复用；增量
Archive 失败时，只清理当前 fingerprint 并自动回退一次 clean Archive。两条路径均在缺少
`SourcePackages` 时先从锁定版本匹配的 Debug、IDE 或已有 Release 缓存预热，再于预热后按
`.last-used` 执行有界 LRU 清理（默认保留含当前指纹共 `3` 份，可用
`EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT` 调整）。

Release 默认启用 CAS，缓存位于长期发布缓存下的 `CompilationCache.noindex`，上限 `16G`。
使用 `EASYDICT_RELEASE_ENABLE_CAS=0` 可关闭。缓存开关区分 DerivedData fingerprint，归档日志按单次
调用 `archive_invocation_id` 独立留档并解析 `CompilationCacheMetrics` 写入 `state/cas-metrics.json`
（区分 `parsed`、`zero_tasks`、`missing`、`unparseable`、`disabled` 状态，并在收尾核验通过后归档到完成记录的
`build_metrics`，不开启诊断备注）；归档前的缓存根与符号链接校验保持 fail-closed，而 Archive 及其 Sparkle 工具暂存成功之后的 `.last-used` 刷新、LRU 剪枝与 `cas-metrics.json` 写盘失败仅记录非阻塞告警，不推翻已生成的 Archive；单次 Archive 的命中率反映当次整体可缓存任务命中情况，若需量化跨指纹与同指纹收益差，
需在全新 DerivedData 下与空 CAS 做独立对照。编译保留实际源码路径，供 Xcode 归档阶段的 Sentry 符号上传读取源码上下文。

## 完整 workflow 检查点

底层 `release` 工作流依次执行：

1. 验证工具、凭据、证书、Sparkle 密钥、已提交的 changelog 和配置。
2. 将同步后的本地 `dev` 和远程 `main` 合并到隔离 worktree。
3. 更新并提交 Xcode marketing version 和 build version。
4. 使用 `asc xcode archive` 归档，并使用 `xcodebuild` 导出。
5. 提交 App 公证、staple 公证票据并验证 Gatekeeper。
6. 生成 Sparkle ZIP 和 DMG，对 DMG 公证并 staple。
7. 生成并严格验证候选 `appcast.xml`。
8. 在 Draft 阶段提交 appcast，原子推送临时分支和带注释版本 Tag，不修改 `dev` 或 `main`。
9. 创建并验证包含 ZIP、DMG 和校验和的 GitHub Draft Release。
10. 发布前在隔离集成 worktree 预检并合入最新本地/远程 `dev` 与冻结 appcast 提交。
11. 发布前核验 Draft 标题、正文与 API 资产，再公开 GitHub Release；公开后验证 API
    资产元数据、digest 和匿名下载端点的状态、长度、类型、ZIP/DMG Range 与 checksum 内容。
12. 公开资产通过后，把含冻结 appcast 的集成结果安全更新到本地 `dev`，并用 lease 原子更新
    远程 `dev`、`main` 和临时发布分支。
13. 对 beta 发布，把上一 GitHub prerelease 提升为 stable。
14. 验证两代 Release、远程引用、资产和公开 Sparkle feed 的完整目标条目，再删除临时分支
    和 worktree。

公开 feed 只在 GitHub Release 发布后更新，因此不会提前宣传不可下载的产物。此前失败会留下
可检查的 Draft 和本地状态，而不是发布一半的 feed。

## 发布实现与文件说明

以下路径都位于 `.agents/skills/release-easydict/`：

- `SKILL.md`：动作路由、授权边界和完成条件。
- `references/release-workflow.md`：Agent 执行 Release 生命周期时必须遵守的决策契约。
- `references/issue-followup*.md`：Issue 跟进流程和决策策略。
- `scripts/asc-workflow.json`：工作流图和检查点。
- `scripts/release-easydict.sh`：稳定命令行入口。
- `scripts/release-auth.sh`：仅由其他脚本 `source` 的库，负责 ASC 文件认证、Sparkle 签名文件选择及凭据校验。
- `scripts/release-common.sh`：路径、发布配置、共享 Archive 参数和共享安全辅助函数。
- `scripts/release_common.py`：Python 脚本共用的原子写、时间戳、SHA-256、env/JSON 读写与 appcast XML 内存序列化。
- `scripts/release_lock.py`：基于内核 `flock` 的版本、阶段、缓存与全局发布互斥锁。
- `scripts/release_manifest.py`：不可变启动 manifest、attempt 绑定与 `resume` 校验。
- `scripts/release_build_cache.py`：`schema=2` 编译缓存指纹计算、DerivedData LRU 清理与 CAS 指标解析。
- `scripts/release_notarize.py`：Apple 公证单次提交、唯一列表恢复、status 轮询状态机与诊断日志拉取。
- `scripts/release-preflight.sh`：环境（含 Git remote fetch/push URL 与 OpenSSL `-rawin`）、凭据和发布状态检查。
- `scripts/release-branch-sync.sh`：发布源 worktree、Draft 临时分支和 Tag 同步。
- `scripts/release-publish-git.sh`：Publish 合并预检、本地 `dev` 更新、lease 推送和清理。
- `scripts/release-redraft.sh` / `scripts/release-redraft-git.sh`：同版本 Draft 的安全替换。
- `scripts/release-build.sh`：版本更新、归档、导出、Sparkle 工具暂存和 build cache 管理。
- `scripts/release-package.sh`：公证编排、ZIP、DMG 和原子校验和。
- `scripts/release-appcast.sh` / `scripts/release-appcast.py`：Sparkle 生成、Ed25519 真实密码学验签与系统最低版本核验。
- `scripts/release_notes.py`：changelog 校验、快照、确定性渲染和正文比对。
- `scripts/release-notes-sync.py`：预览或同步已发布正文、`main`/`dev` appcast 和本地分支。
- `scripts/release_content.py`：捕获已发布内容快照（`capture`）、验证或归一化 Draft 标题为版本号（`apply`）及校对 bot PR 策略（`validate-pr-policy`）。
- `scripts/release_issues.py` / `scripts/release_pr_policy.py`：Issue 跟进和统一 PR 过滤策略。
- `scripts/release-completion.py`：生成或读取 `.tmp/release/asc/completion/<run-id>.json` 发布完成收尾记录。
- `scripts/release-cleanup.py`：预览并安全清理已完成版本的 `.tmp/release/<version>/` 归档。
- `scripts/release-github.sh`：幂等 Draft/正式发布、Release 标题与发布前资产 digest 验证。
- `scripts/release-verify.sh`：本地产物、公开 Release 资产和最终远程状态验证。
- `scripts/release-public.py`：公开 HTTP 头、GitHub 资产 digest、appcast 条目和 checksum 校验。
- `scripts/requirements.txt`：固定 Markdown 渲染器依赖。
- `assets/export-options.plist`：Developer ID 导出配置。
- `tests/`：正文、appcast、Git 流程、Draft 替换、Issue、日志同步和缓存等行为测试。

## Fail-closed 条件

遇到以下情况，流程必须停止并保留可恢复现场：

- 发布所需的 ASC 配置、ASC 私钥或 Sparkle 签名文件缺失，或位置、所有者与权限不符合要求；
- 发布脚本存在未提交修改，无法证明使用的是可复现工具；
- changelog 缺失、未提交、格式无效、渲染器不匹配、冻结后漂移或与 Release 正文不一致；
- detached dev 同步、release worktree 或 Publish 集成发生合并冲突；
- release worktree 脏，或 checkout 中的本地 `dev` 在 Publish 时有未提交修改；
- 远程 `dev`、`main` 或临时发布分支发生 lease 竞态；
- 远程 `origin` fetch/push URL 与配置仓库不一致，或发布 `sync-notes --execute` 时本地 `dev` 领先 `origin/dev`；
- 已有 Tag 对象 OID 或 peeled commit 与冻结 Draft 状态不一致；
- 同名远程资产大小不同；
- App/DMG 签名、公证、stapling、Gatekeeper，或 Sparkle appcast Ed25519 密码学验签/公钥/系统最低版本验证失败；
- 旧 appcast 条目发生非预期变化；beta 轮换只允许上一条 beta 移除 channel；
- 上一 beta Release 缺失、仍为 Draft 或 promotion 失败；
- GitHub Release 标题非 `<version>`，或资产名称、上传状态、大小、类型、SHA-256 digest 不一致；
- 匿名 ZIP、DMG、checksum 的状态、长度、类型、Range 或 checksum 内容不一致；
- GitHub 正文、引用或公开 appcast 完整目标条目的最终远程验证失败。

发布失败时不执行 Issue 动作。Release 已发布而 Issue 后续失败时，不回滚 Release，使用
`issue-followup resume <version>` 继续。

## 修改发布工具后的验证

修改发布 Skill、脚本或 helper 后，至少运行：

```bash
python3 -m unittest discover \
  -s .agents/skills/release-easydict/tests \
  -p 'test_*.py'
python3 -c '
import pathlib
for p in sorted(pathlib.Path(".agents/skills/release-easydict").rglob("*.py")):
    compile(p.read_text(encoding="utf-8"), str(p), "exec")
print("OK")
'
for f in .agents/skills/release-easydict/scripts/*.sh; do
  /bin/bash -n "$f" && bash -n "$f" || exit 1
done
jq -es 'length == 1' \
  .agents/skills/release-easydict/scripts/asc-workflow.json >/dev/null
asc workflow validate \
  --file .agents/skills/release-easydict/scripts/asc-workflow.json
git diff --check
```

同时检查 Skill 与维护指南中的相对 Markdown 链接目标和章节锚点有效，且未写入机器本地绝对路径。`xcodebuild`、Archive、公证及远程 GitHub 写入必须按具体任务单独授权和验证；文档与单元测试通过不等于真实发布通过。
