# Agent 构建与预检脚本

`.agents/scripts/` 提供 Easydict 的确定性构建、静态预检与 Debug 实例管理入口；触发条件与交付门禁见 [`docs/agents/build-and-test.md`](../../docs/agents/build-and-test.md)。

## 构建与测试（`xcode-build.sh`）

从仓库根目录运行（其他目录调用时使用绝对路径）：

```bash
.agents/scripts/xcode-build.sh verify
.agents/scripts/xcode-build.sh verify -only-testing:EasydictTests/UtilityFunctionsTests
.agents/scripts/xcode-build.sh release-build
.agents/scripts/xcode-build.sh build
.agents/scripts/xcode-build.sh test -only-testing:EasydictTests/UtilityFunctionsTests
.agents/scripts/xcode-build.sh test -testPlan LocalEnvironment '-only-testing:EasydictTests/QianfanServiceTests/validatesQianfanTranslation()'
.agents/scripts/xcode-build.sh build-for-testing
.agents/scripts/xcode-build.sh test-without-building -only-testing:EasydictTests/UtilityFunctionsTests
.agents/scripts/xcode-build.sh prune   # 手动清理孤儿 worktree 或闲置超 3 天的 DerivedData
```

- `verify` 和 `release-build` 见[验证复用](#验证复用)。其余构建与测试固定使用 `Easydict.xcodeproj`、`Easydict` scheme 和 Debug 配置；其他 `xcodebuild` 参数直接追加（锁定依赖加 `-onlyUsePackageVersionsFromResolvedFile`，无本机签名配置加 `CODE_SIGNING_ALLOWED=NO`）；`test-without-building` 须复用同一工作树、同一配置与同一测试计划的最终构建产物。
- 同一 macOS 用户的所有工作树共用四个构建名额，手动和自动任务统一等待。每次默认 `-jobs 2`，自定义构建可降至 `-jobs 1`。验证缓存直接命中时不排队。取消等待直接结束该命令，已启动的子进程退出后才会释放名额。不删除或重建使用中的锁文件。
- 从可信 dev 使用 `"$DEV/.agents/scripts/xcode-build.sh" --worktree "$CHECKOUT" build-for-testing` 构建已审查的旧工作树。特殊参数使用 `"$DEV/.agents/scripts/xcode-build.sh" --worktree "$CHECKOUT" raw test-without-building -xctestrun "$SPEC" -destination platform=macOS`。raw 只负责排队和限制作业数，保留原生命令输出及退出码，调用者负责隔离产物和检查警告。
- 跨工作树时用同一套可信脚本管理桌面和调试实例，例如 `"$DEV/.agents/scripts/agent-debug-app.py" --worktree "$CHECKOUT" status --json`。默认启动补建仍走该套构建脚本。验证记录同时核对候选与实际使用的构建脚本。
- 每个 DerivedData 目录通过 `.easydict-build.lock` 串行隔离；接入 `xcbeautify` 等管道前先设 `set -o pipefail`。
- `build` / `build-for-testing` / `test` 会汇总 `Project warnings` 并在存在项目自身编译器或 SwiftLint 警告时返回非零退出码；第三方依赖或工具链提示另记为 `Other warnings`。

## 静态预检（`agent-preflight.py`）

```bash
.agents/scripts/agent-preflight.py                      # 运行预检
.agents/scripts/agent-preflight.py --base <ref>         # 包含 <ref>..HEAD 已提交范围
.agents/scripts/agent-preflight.py --only debug_signing # 仅检查 Debug 签名
.agents/scripts/agent-preflight.py --skip-swiftlint     # 跳过 SwiftLint（仅临时排查，不得用于交付）
.agents/scripts/agent-preflight.py --skip-skill-tests   # 跳过项目专属 Skill 测试
```

用 `.agents/scripts/agent-preflight.py --only json_xcstrings` 单独检查应用的两个字符串目录。常规预检和 macOS CI 也按工程 `knownRegions`（除 `Base`）检查所有可翻译条目，要求译文非空且状态为 `translated`。仅 `InfoPlist.xcstrings` 自动提取的源语言原文允许 `new`。当前目录均使用单一 `stringUnit`，引入复数或设备变体时须同步扩展检查。

预检涵盖空白与冲突标记、Shell/Python 语法、JSON/`.xcstrings` 合法性与`Localizable.xcstrings` 全量 key 命名和应用字符串目录的翻译完整性、新增源码命名、Markdown 相对链接与锚点、[PR 模板](../../docs/agents/skills.md#pr-模板同步)二级标题及顺序（`pr_templates`）、Debug 签名（`debug_signing`：同时校验工作树与暂存区）、增量测试控制策略（`test_policy`：拦截生产测试 hook、运行时方法替换、`URLProtocol` / 本地 HTTP 服务替身及临时测试残留），以及受影响的项目专属 Skill 测试（`maintainer-inbox` / `release-easydict` / `submit-issue`）。

`swiftlint lint --strict` 仅在涉及 `Easydict/`、`EasydictCLI/`、`EasydictTests/`、`BuildTools/Package.swift`、`BuildTools/Empty.swift`、`.swiftlint.yml` 或 `Easydict.xcodeproj/project.pbxproj` 变更时运行；若此时找不到 `swiftlint` 二进制将直接失败（仅文档或构建图外脚本变更会跳过）。涉及 Swift 变更且 `.swiftlint.yml` 未变更时定向检查变更的 Swift 文件，否则全仓检查。

## Debug 实例管理（`agent-debug-app.py`）

```bash
.agents/scripts/agent-debug-app.py status           # 只读查看运行实例与 Xcode 会话
.agents/scripts/agent-debug-app.py queue            # 查看持有者和排队顺序
.agents/scripts/agent-debug-app.py acquire          # 退出码 0 才可开始，75 表示等待
.agents/scripts/agent-debug-app.py stop             # 停止冲突的 Debug 实例或 Xcode 调试会话
.agents/scripts/agent-debug-app.py launch           # 校验新包、关闭旧实例，再启动当前工作树的唯一 Debug 应用
.agents/scripts/agent-debug-app.py cleanup          # 退出测试实例并恢复先前停止的 Xcode 会话
.agents/scripts/agent-debug-app.py release          # 设置恢复后释放，下一位可重试
# 取消尚未获得的排队请求用 cancel
```

可信本地 UI 验证先从主工作树复制被忽略的 `Easydict-debug.local.xcconfig`（已有配置时保留），在排队前运行无额外参数的 `.agents/scripts/xcode-build.sh build`。无签名验证可能覆盖同目录下的应用。默认 `launch` 拒绝 `XCODE_XCCONFIG_FILE` 外部覆盖，核对当前工作树、输入、本机签名配置和应用状态，缺少有效记录时自动补建。停止旧实例前再次核验产物和签名。涉及系统权限时传 `launch --require-team "$TEAM_ID"`，并核实目标进程的实际权限。显式指定其他 `--app-path` 时须自行确认隔离产物来源和身份。

先用 `status` 核对归属。默认 `launch` 通过 Xcode 停止调试，按 PID 退出残留实例，确认退出后再启动。
仅在用户明确要求多实例时使用 `--allow-multiple`。同一工作区有多个旧实例时，`cleanup` 只恢复一次调试。

同一 Mac 用户下所有接入队列的仓库共用 `~/Library/Application Support/Agent-UI/debug-queue.json`。每项验证固定工作树和唯一任务 ID。并行任务在每条命令前指定同一 `--session <任务ID>` 或设置 `EASYDICT_UI_SESSION`。默认依次取维护任务 ID、Codex 或 Antigravity 对话 ID。同一对话内并行时必须显式区分任务。

- 准备好再申请。手动开发默认 `acquire --priority high`，维护者交办或自提的后台任务用 `--priority normal`，其他自动任务默认 `low`。维护任务加 `--number <编号>`。保留已占用的队首，同级先到先用，等待达到 10 分钟的任务不再被新任务插队。
- 退出码 75 表示排队中，可继续独立检查，每 1–5 分钟按原身份重试，只有返回 0 才能接触桌面或共享状态。等待者取消用 `cancel`，队首完成清理后用 `release`。每次操作刷新活动时间，长操作间用 `heartbeat` 核对归属。队列仅在申请和释放时清理超过 15 分钟未续期的未领取等待票，重试可重新入队。
- `queue` 显示身份、状态和空闲秒数。持有者超时不代表结束。中断后先核实原会话、工作树、PID、偏好和恢复记录，由原任务恢复环境并清理再释放。归属不明时保留并报告，不借用身份、不强删队列。

确认原任务已结束时，在原工作树按原身份完成恢复、清理和释放。每个工作树的 `.tmp/agent-debug-session.json` 只记录最近启动的一个实例。
`stop` 和默认 `launch` 按 PID 与应用路径核对其他工作树的记录，无法据此保护未记录的实例。
遇到其他工作树占用时，等原工作树清理后重试，包括推迟恢复的 `cleanup`。
归属不明或启停、恢复失败时保留现场并报告，不用 `open` 绕过脚本。

## 验证复用

- `verify` 仅供同一可信本地仓库使用，固定 Debug、无签名、锁定依赖。无用例时只判断编译门禁，未命中执行 `build-for-testing`。同仓工作树按输入指纹保留最近 24 小时最多 100 份零项目警告的成功记录。相同输入的纯编译请求只构建一次，等待者重新核对指纹，前次失败可重建。命中不保证本地有产物。
- `verify --force` 跳过成功记录与免编译复测，仍允许 Xcode 增量构建。Debug 构建失败或出现项目警告时撤销对应记录，单纯测试断言失败仍须处理。共享编译锁最多等待 600 秒（`EASYDICT_VERIFY_WAIT_SECONDS` 可设为非负秒数），超时返回 75，稍后重试。记录目录不可用时保留工作树锁并正常构建。
- 可先传 `-testPlan Default` 或 `-testPlan LocalEnvironment`，再传一个或多个 `-only-testing:EasydictTests/…`。省略计划等同于显式 `Default`。每次都运行测试。同工作树、同配置、同计划且产物清单和文件状态未变时走 `test-without-building`，否则走 `test`。仅在 `build-for-testing` 后找到唯一匹配计划、架构、宿主与测试包的 `.xctestrun` 时直接使用该文件，其余复用走工程与 Scheme。脚本从本次新增的 xcresult 逐项匹配套件或方法。任一项未命中、跳过、失败或无法确认时返回非零，参数化用例检查各组结果。
- 记录位于 `~/Library/Caches/Easydict/Verification`，按源码与资源、测试、工程、依赖锁、配置、脚本、Xcode、SDK 和环境计算指纹。忽略 Finder 和 Xcode 用户界面状态、终端显示等非构建信息。`verify` 固定无签名设置，本地配置仅包含被覆盖的三项签名值时不影响复用。两个固定入口均拒绝 `XCODE_XCCONFIG_FILE`。输入在执行期间变化须重跑。需要新产物或独立验证、修改依赖检出或本机工具、使用额外参数时直接用原始 `build-for-testing` / `test`。按[信任矩阵](../skills/maintainer-inbox/references/tasks-and-verification.md#信任矩阵)需隔离的代码禁用 `verify`，在无凭证的独立环境隔离缓存与产物。
- `release-build` 仅执行本机架构无签名 Release 构建，锁定依赖，关闭 Sentry 自动上传。使用带 `release-` 前缀的同级 DerivedData，复用依赖预热与 CAS，不读写 Debug 验证记录，不用于发布。
- 输出分别报告指纹核对、依赖预热与清理、Xcode 命令和记录耗时。分析具体构建阶段时对原始构建命令追加 `-showBuildTimingSummary`。

## 环境变量与缓存

| 环境变量 | 默认行为 | 何时设置 |
| --- | --- | --- |
| `EASYDICT_AGENT_DERIVED_DATA_PATH` | `~/Library/Developer/Xcode/DerivedData/Easydict-Agent/<checkout-id>` | 同一工作树并发构建时分别指定绝对路径 |
| `EASYDICT_AGENT_CAS_PATH` | `~/Library/Caches/Easydict/CompilationCache.noindex` | 需要隔离编译缓存时指定绝对路径 |
| `EASYDICT_AGENT_CAS_LIMIT_SIZE` | `16G`（命令行指定 `COMPILATION_CACHE_LIMIT_SIZE` 或 `COMPILATION_CACHE_LIMIT_PERCENT` 时忽略此环境变量） | 设为 `0`（不限）、字节整数或 `K`/`M`/`G`/`T` 后缀 |
| `EASYDICT_AGENT_DISABLE_CAS` | 启用共享 CAS、Swift/Clang 前缀映射并关闭 CLI 索引 | 设为 `1` 以用真实源码路径调试或绕过沙盒 CAS 限制 |
| `EASYDICT_AGENT_PRUNE_DAYS` | `3`（默认 DerivedData 路径下清理孤儿或过期目录，构建时按 1 小时间隔节流；`prune` 子命令立即执行） | 调整保留天数，设为 `0` 关闭 |
| `EASYDICT_AGENT_DISABLE_PRUNE` | 自动清理开启（尽量保留一份 `SourcePackages` 种子） | 设为 `1` 跳过清理 |

- 首次构建由 [`xcode_packages.py`](xcode_packages.py) 按 `Package.resolved` 复用本机匹配的 `SourcePackages` 种子，无可用种子时回退 Xcode 解析。
- 需要本机签名时从主工作树复制 `Easydict-debug.local.xcconfig`；需在保留本地源码断点的同时复用 SDK 编译缓存时，可在其中启用 `COMPILATION_CACHE_ENABLE_CACHING = YES` 并关闭 `SWIFT_ENABLE_PROJECT_PREFIX_MAPPING` / `CLANG_ENABLE_PROJECT_PREFIX_MAPPING`（对照见 [本机对照记录](../../docs/histories/2026-11/2026-11-30-agent-xcodebuild.md)）。

## 解密日志使用统计

```bash
.agents/scripts/decrypt-usage.swift "/path/to/Easydict.log.zip"
```

在维护者 Mac 上直接读取 ZIP 中的 `settings.json`，用登录钥匙串里的 `Easydict Usage Diagnostics v1` 私钥解密 `usage`，向标准输出打印 JSON。无需解压或提供密码参数。不要把输出贴到公开 Issue。

应用只内置公钥。轮换密钥时同步更新导出版本和脚本，保留旧版私钥以读取旧日志。丢失私钥后无法从仓库恢复。
