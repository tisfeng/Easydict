# Easydict 发布规范与维护指南

本文记录 Easydict macOS 应用发布的统一脚本入口、凭据准备、隔离 Git/构建架构、状态恢复与开发后校验规范。Agent 执行发布决策契约详见 [.agents/skills/release-easydict/SKILL.md](../../.agents/skills/release-easydict/SKILL.md) 与 [Release 生命周期契约](../../.agents/skills/release-easydict/references/release-workflow.md)。

## 统一入口与常用命令

| 场景 | 命令 | 说明 |
| --- | --- | --- |
| 预览发布步骤 | `release-easydict.sh release <ver> --dry-run` | 不写入状态，输出有序步骤 JSON |
| 本地预检、打包与校验 | `release-easydict.sh prepare <ver> [--channel beta\|stable] [--build-number N] [--force-clean]` | 更新版本、Archive/Export、双公证、生成 ZIP/DMG/appcast 并本地校验 |
| 创建或复用 Draft | `release-easydict.sh draft <ver> [--replace-draft] ...` | 先提供 GitHub Draft 审阅链接，构件验证通过后推送发布引用并补齐附件 |
| 公开已验证 Draft | `release-easydict.sh publish <ver>` | 合入并推送 `dev`/`main`/Tag，公开 Release，校验证书与直链后跟进 Issue 与清理 |
| 全流程发布 | `release-easydict.sh release <ver> [--channel beta\|stable] [--build-number N]` | 依次执行 `draft` → `publish` → `issue-followup` → 清理 |
| 中断续跑 | `release-easydict.sh resume <run-id> [--dry-run]` | 从 `.tmp/release/runs/<run-id>.json` 与 `state.json` 恢复 |
| 同步已改日志 | `release-easydict.sh sync-notes <ver> [--execute]` | 预览或同步 `changelog/<ver>.md` 至 GitHub Release 与 `appcast.xml` |
| 清理临时工作区 | `release-easydict.sh cleanup <ver> [--execute]` | 安全移除隔离 worktree 与状态（保留 `.tmp/release/cache`） |

> 所有命令前缀均为 `.agents/skills/release-easydict/scripts/`；`scripts/release.py`、`scripts/release_notes.py`、`scripts/release_content.py`、`scripts/release_issues.py` 与 `scripts/release_pkg/` 提供对应模块能力与兼容 CLI 入口。

## 凭据与环境初始化

1. **GitHub CLI**：`gh auth status` 处于登录态，具备仓库读写和 Release 管理权限。
2. **App Store Connect API Key**：通过环境变量 `EASYDICT_RELEASE_ASC_CONFIG`（默认 `~/.config/easydict/release/asc-config.json`）或 [`release-auth.sh`](../../.agents/skills/release-easydict/scripts/release-auth.sh) 自动设置 `ASC_CONFIG_PATH`、`ASC_PROFILE="Easydict Release"`、`ASC_BYPASS_KEYCHAIN=1`、`ASC_STRICT_AUTH=1` 并清理竞争 `ASC_KEY_ID` 等变量（支持 macOS 系统 Bash 3.2 `source`），供 `asc` CLI 完成版本校验、Xcode 归档与 Apple 公证。
3. **Sparkle Ed25519 私钥**：读取 `SPARKLE_PRIVATE_KEY_FILE`（默认 `~/.config/easydict/release/sparkle-ed25519.key`，权限 `0600`、目录 `0700`、无扩展 ACL 且位于 Git worktree 之外），并校验证书与仓库公钥配置一致。
4. **零第三方 Python 依赖**：发布工具全部基于系统标准库运行（含零依赖 Markdown → HTML5 渲染器与原子状态/HTTP 工具），不依赖虚拟环境或 `pip install`。

## 发布架构与 Git 模型

```text
仓库工作区 (.gitignore 忽略 .tmp/release/)
└── .tmp/release/
    ├── cache/                       # 跨版本共享构建缓存 (worktree + DerivedData LRU + CAS)
    ├── runs/<run-id>.json           # resume 运行元数据
    ├── completion/<run-id>.json     # 发布完结记录
    └── <version>/
        ├── state.json               # 进程内调度器单文件原子状态 + completed_steps
        ├── worktree/                # 脱离 dev-sync 创建版本提交与 release/sync-<version>
        ├── dev-sync/                # 隔离同步 origin/dev 而不干扰用户当前 checkout
        ├── publish-integration/     # 发布时把 release/sync-<ver> 集成回 dev
        ├── publish-main-integration/# 发布时集成回 main 并打 tag
        ├── artifacts/               # Easydict.zip, Easydict.dmg, SHA256SUMS.txt
        ├── appcast/appcast.xml      # 候选 appcast.xml（附带 SHA-256 与 Sparkle 签名校验）
        └── state/issue-followup/    # Schema v3 Issue/PR 候选、决策、计划、汇总与动作记录
```

- **版本与构建流水线**：先同步 `origin/dev` 到隔离 worktree；更新 Xcode 工程 `MARKETING_VERSION` 与单调递增 `CURRENT_PROJECT_VERSION`；利用 `.tmp/release/cache` 中的热构建工作区与 DerivedData LRU 缓存执行 `archive` → `export` → App 公证装订；随后 **并发执行**「Sparkle ZIP 打包 + 候选 Appcast 生成」与「DMG 打包 + DMG 公证装订」，大幅压缩打包耗时；最后 5 路并发验证签名、装订、`spctl`、校验和及 XML 节点。
- **Fail-Closed 发布会合与并发锁**：`.tmp/release/locks/` 通过 `flock` 对单版本操作、`build-cache` 构建缓存和全局发布 `publish-global` 上锁；`publish` 公开 GitHub Release 前复核 `origin/dev`、`origin/main`、`origin/release/sync-<ver>` 与冻结 SHA-256 未漂移；`origin/main` 若仅新增无关版本提交则在集成提交前安全对齐，若存在冲突或不可安全快进则立即中止。
- **发布收尾**：远程资产 HTTP `206` 与 `raw.githubusercontent.com` 的 `appcast.xml` 收敛验证通过后，进入 [发布后 Issue 跟进](../../.agents/skills/release-easydict/references/issue-followup.md)，随后自动执行 `cleanup`。

## 状态日志与恢复

- 工作流日志位于 `.tmp/release/<version>/logs/`；步骤状态全部记录在 `.tmp/release/<version>/state.json`。
- 任何步骤中断（网络超时、等待人工撰写 `decisions.json`、`publish` 半途重试）均可运行 `release-easydict.sh resume <run-id>` 幂等续跑已完成之后的步骤。
- 注意区分已创建的 GitHub Draft：若确实需要废除重做当前版本 Draft，确认无活跃发布锁后传 `draft <ver> --replace-draft`。

## 修改发布工具后的验证

变更 `.agents/skills/release-easydict/` 任意脚本或文档后，必须全部通过以下只读本地校验：

1. `python3 -m py_compile` 覆盖所有 `release-easydict` 脚本与模块；
2. `/bin/bash -n` 检查 `release-easydict.sh` 与 `release-auth.sh`（确保兼容 macOS 系统 Bash 3.2）；
3. `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`（零跳过、全部通过）；
4. `.agents/skills/release-easydict/scripts/release-easydict.sh release 9.9.9 --dry-run`（不创建 `.tmp/release/9.9.9`）；
5. `git diff --check` 与相对 Markdown 链接/锚点有效性检查。


## 耗时与网络

每次运行的耗时记录保留在 `.tmp/release/completion/timings/<run-id>.jsonl`。每行包含版本、阶段名、开始时间、耗时秒数和成功状态。恢复时追加记录，清理版本目录不会删除它。对照时先看 `draft` 总墙钟时间和 `preview_draft` 的完成时刻。子阶段包含在父阶段内，不能直接累加。

- `dependency_seed` 记录依赖缓存准备。优先使用完整匹配的缓存。仅在持有发布构建锁时尝试部分复用，来源须匹配，先检查种子的实际检出版本，再由 Xcode 按 `Package.resolved` 解析剩余依赖。无合适种子时正常解析。
- 只有 `publish` 和 `release` 在公开附件、Git 引用、Tag 与远端 appcast 验证通过后才执行 `sentry_upload`，包括 Beta 和稳定版。Xcode 构建和归档、CI、`prepare`、`draft` 与预演不会上传。发布时设置 `EASYDICT_SKIP_SENTRY_UPLOAD=YES` 可跳过。
- 归档时记录 dSYM 内 DWARF 文件的 SHA-256。上传前核对摘要和版本提交，持构建缓存锁检出对应源码并确认干净，再上传调试符号和源码上下文。旧草稿缺少摘要或材料不匹配时跳过。普通失败最多尝试三次，超时或中断后结果不明时不自动重发。失败材料保留在 `.tmp/release/sentry-retry/<版本>/<提交>/`，先在 Sentry 核对符号是否已收到，再决定是否补传。
- `app_submit` 和 `dmg_submit` 包含提交及上传请求。`*_apple_wait` 包含客户端轮询与等待，不等于服务端纯处理时间。`*_staple` 记录公证票据装订。`github_upload` 记录补传附件的时间。
- `EASYDICT_NOTARY_DIRECT_HOST`、`EASYDICT_GITHUB_DIRECT_HOSTS` 和 `EASYDICT_SENTRY_DIRECT_HOSTS` 仅对相应上传进程追加免代理域名。Apple 与 GitHub 默认沿用环境，Sentry 默认追加 `sentry.io,.sentry.io`。显式传空字符串可停止追加，已有的 `NO_PROXY` 和 `no_proxy` 仍生效。切换前先分服务实测，不能由一次连接延迟推断大文件吞吐。
