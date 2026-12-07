# Easydict 发布与维护指南

本文面向人类维护者，说明本机环境、凭据配置、CLI 入口与恢复路径（不保存真实密钥，也不替代脚本内的安全校验）。日常发布请直接通过 `release-easydict` Skill 编排；Agent 执行契约、内容决策与故障恢复细则见 [Release 生命周期契约](../../.agents/skills/release-easydict/references/release-workflow.md) 与 [发布后 Issue 跟进契约](../../.agents/skills/release-easydict/references/issue-followup.md)。

## 发布架构与 Git 模型

- **入口与渠道**：`release-easydict.sh <action> <version> [options]`（转发至 `release.py` / `asc workflow`），默认 `beta` channel（正式版传 `--channel stable`）。常用动作：`prepare`、`draft`（支持 `--replace-draft`）、`publish`、`release`、`resume <run-id>`、`sync-notes [--execute]`、`cleanup [--execute]`；参数与默认值见 `--help`。
- **分支与安全隔离**：流程只消费已提交的本地 `dev`，保持当前 checkout 与未提交修改不变。`draft` 在隔离 `release/sync-<version>` worktree 冻结提交并仅原子推送临时分支和版本 Tag（不改 `dev`/`main`）；`publish` 先在隔离 worktree 预检合并冲突，公开 GitHub Release 并完成 API 资产 digest 与匿名下载验证后，才用 `--force-with-lease` 推进 `origin/dev`、`origin/main` 并快进本地 `dev`（`beta` 发布同时将上一条 beta 晋升为 `stable`）。
- **未完成旧现场**：若同版本仅留下本地干净临时 worktree 且远端无 Tag，新的 `prepare`/`draft`/`release` 会归档旧目录后从最新本地 `dev` 重建；否则 fail-closed 保留现场并停止。

## 发布前准备

### 工具

Preflight 自动检查所需系统与构建工具（`asc`、`codesign`、`create-dmg`、`gh`、`git`、`xcodebuild`、`xmllint`、支持 `pkeyutl -rawin` 的 Homebrew `openssl@3`、Sparkle `generate_appcast` 等；系统 `/usr/bin/openssl` 为 LibreSSL 不支持 `-rawin`，可通过 `OPENSSL_BIN`、`GENERATE_APPCAST`、`SPARKLE_BIN_DIR` 指定）。安装 Python 依赖并检查 GitHub 认证：

```bash
python3 -m pip install -r .agents/skills/release-easydict/scripts/requirements.txt   # Markdown==3.8.1
gh auth status
```

### `asc` CLI

安装 [App Store Connect CLI](https://github.com/rorkai/App-Store-Connect-CLI) 供 `asc workflow`、Archive 与公证使用：

```bash
brew install asc
asc version
```

### App Store Connect API 账号

发布使用仓库外专用文件配置（避免 Homebrew `asc` 升级触发钥匙串重复授权），固定选择 `Easydict Release` profile（默认 `~/.config/easydict/release/asc-config.json`，可用 `EASYDICT_RELEASE_ASC_CONFIG` 覆盖）。在 App Store Connect 的 **Users and Access → Integrations → API** 创建 **App Manager** 权限 key，下载 `.p8` 私钥后按 `700`/`600` 权限放入受限目录（不可为符号链接、不得入库）：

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

`prepare`、`draft`、`publish`、`release` 和 Release `resume` 会强制校验权限并以隔离环境变量运行（不回退钥匙串）。子 Shell 只读诊断：

```bash
(
  set -euo pipefail
  source .agents/skills/release-easydict/scripts/release-auth.sh
  configure_release_auth
  asc auth status --validate
  asc auth doctor
)
```

### Developer ID 与 Team ID

默认值定义在 `.agents/skills/release-easydict/scripts/release_pkg/core.py`（`RELEASE_TEAM_ID=45Z6V4YD5U`、`RELEASE_SIGN_IDENTITY=Developer ID Application: Canglong Dai (45Z6V4YD5U)`），须与 `.agents/skills/release-easydict/assets/export-options.plist` 的 `teamID` 一致；用 `security find-identity -v -p codesigning` 核对本机证书。

### Sparkle Ed25519 密钥

首次从 Keychain 导出私钥至 `~/.config/easydict/release/sparkle-ed25519.key`（目录 `700`、文件 `600`，支持 `SPARKLE_PRIVATE_KEY_FILE` 覆盖）：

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

### 公证直连与 Sentry 符号

- **公证上传**：默认直连 `notary-submissions-prod.s3.us-west-2.amazonaws.com`（保留原代理排除列表），可通过 `EASYDICT_NOTARY_DIRECT_HOST`（设空关闭直连）、`ASC_UPLOAD_TIMEOUT`（默认 `15m`）、`EASYDICT_NOTARY_TIMEOUT_SECONDS`（默认 `3600`）与 `EASYDICT_NOTARY_POLL_INTERVAL` 调整。
- **Sentry dSYM**：由 Xcode `Upload Debug Symbols to Sentry` Build Phase 在 Release 阶段独立上传（失败仅告警，不影响构建；可用 `EASYDICT_SKIP_SENTRY_UPLOAD=YES` 跳过或 `EASYDICT_SENTRY_DIRECT_HOSTS` 调整直连域名）。

### GitHub CLI 与 Git 远程

GitHub API 使用 `gh` 会话，Git 推送使用本地 remote SSH/HTTPS 凭据（目标仓库默认 `tisfeng/Easydict`）。

## 人工操作速查

1. **准备 changelog**：编写先英文后中文的双语 `changelog/<version>.md`（[内容决策](../../.agents/skills/release-easydict/references/release-workflow.md#内容决策)；GitHub 展示完整双语正文，Sparkle 按系统语言匹配 `en` / `zh-Hans` / `zh-Hant`），运行 `python3 .agents/skills/release-easydict/scripts/release_notes.py validate --file changelog/<version>.md --version <version> --require-bilingual` 后提交到本地 `dev`。
2. **创建 / 替换 Draft**：`./.agents/skills/release-easydict/scripts/release-easydict.sh draft <version> [--channel beta|stable] [--replace-draft]`。
3. **人工核验并发布**：检查 GitHub Draft 标题（须等于 `<version>`）、正文与附件后运行 `publish <version>`（完成后自动进入[发布收尾](../../.agents/skills/release-easydict/references/issue-followup.md#发布收尾)）。
4. **修订已发布日志**：[已发布日志的独立同步](../../.agents/skills/release-easydict/references/release-workflow.md#已发布日志的独立同步)（先预览 `sync-notes <version>`，确认后加 `--execute`）。

<a id="状态日志与恢复"></a>

## 状态、日志与恢复

失败时保留终端输出的 `run-id` 与状态目录，修复根因后执行 `./.agents/skills/release-easydict/scripts/release-easydict.sh resume <run-id>`（**不要手工 rebase、强推或删除现场**）。

- `.tmp/release/locks/`：`flock` 锁与 `active-publication.json`。
- `.tmp/release/<version>/`：`attempt.env`、`state/`（构建、公证、Draft、Publish、Issue 跟进状态）、`notary/`（未 staple 公证制品）、`tools/sparkle/`、`logs/`（`workflow-<run-id>.json/.log` 与分步日志）。
- `.tmp/release/asc/`：原始 `runs/`、`manifests/`（含 `tooling_sha256` 防漂移校验）与 `completion/<run-id>.json`。
- `.tmp/release/cache/`：长期发布构建 worktree、DerivedData LRU 缓存（默认保留 `3` 份，可用 `EASYDICT_RELEASE_DERIVED_DATA_KEEP_COUNT` 调整）与 `CompilationCache.noindex`（默认 `16G` CAS，`EASYDICT_RELEASE_ENABLE_CAS=0` 可关闭）。

发布收尾完成后自动清理版本归档并保留跨版本缓存与完成记录（可手动运行 `cleanup <version> [--execute]`）。

## 修改发布工具后的验证

```bash
.agents/scripts/agent-preflight.py
python3 .agents/skills/release-easydict/tests/run_fast.py
asc workflow validate --file .agents/skills/release-easydict/scripts/asc-workflow.json
```

若宿主默认 Python 未安装 `Markdown==3.8.1`，可用 `uv run --with Markdown==3.8.1 python3 .agents/skills/release-easydict/tests/run_fast.py`。`xcodebuild`、Archive、公证及远程写入须按具体任务单独授权验证。
