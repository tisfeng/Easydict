# 构建与测试

## 从源码构建

推荐使用 Xcode 27（Apple 芯片 Mac，macOS Tahoe 26.6 或更高版本）。Xcode 26.6 的 `actool` 会在编译应用图标时失败。

1. 克隆仓库并切换到 `dev`，用 Xcode 打开 `Easydict.xcodeproj`。
2. 等 Swift Package Manager 按 `Package.resolved` 解析依赖后，选择 `Easydict` scheme，按 ⌘R 运行。
3. 经常调试划词或 OCR 时，建议在仓库根目录运行 `./BuildTools/setup-team.sh` 配置 Apple Development 签名，避免重新构建后反复授权。脚本支持 Team ID、`--adhoc` 和 `--uninstall`。

## Build from source

We recommend Xcode 27 on an Apple silicon Mac running macOS Tahoe 26.6 or later. In Xcode 26.6, `actool` fails to compile the app icon.

1. Clone the repository, check out `dev`, and open `Easydict.xcodeproj` in Xcode.
2. Once Swift Package Manager resolves dependencies from `Package.resolved`, select the `Easydict` scheme and press ⌘R.
3. If you often debug text selection or OCR, run `./BuildTools/setup-team.sh` from the repository root to configure Apple Development signing and avoid repeated permission prompts after rebuilds. The script accepts a Team ID, `--adhoc`, or `--uninstall`.

## 测试与验证原则

### 验证范围与交接

围绕用户要完成的操作、本次改动的主体功能、重要行为和常见使用场景验证。有真实反馈、明确要求或能说明触发路径和实际影响的故障时再针对性扩展。范围外的假设不测试，也不写进计划、审查意见、PR、报告、缺口或后续任务。已证实的问题、必要验证失败和真实阻塞要如实记录。

维护者在可信本地工作树开发并准备提交 PR 时，由开发 Agent 执行以下交接。使用本地 dev 的维护脚本，`CHECKOUT` 为本次开发工作树的绝对路径，`INBOX` 为该脚本的绝对路径。

1. 验证最终改动时用 `python3 -B "$INBOX" verification --snapshot --worktree "$CHECKOUT"` 保存返回的 `tree`。临时索引包含尚未提交的源码。验证后若有改动，先核对影响并更新验证，不能用提交后的快照冒充之前的结果。
2. 完成本地提交后、`submit-pr` 写入前，将 JSON 从标准输入传给 `python3 -B "$INBOX" verification --worktree "$CHECKOUT"`。传原 `tree`、验证所依据的目标提交完整 SHA `base` 和非空 `checks` 对象。用 `build`、`tests`、`review`、`ui.场景名` 等键，值记录实际输入、结果和可核对的日志或截图位置，仅记录已通过项。每次提交完整记录，替换该 head 的旧记录。无对应实测时不创建。不要存敏感数据。
3. 维护系统按 head 自动关联本人 PR。用 `show` 的 `localVerification` 核对候选、范围、证据和实际目标分支。仅正文、截图变化不重测。基线或实现变化时核对差异、依赖、权限和受影响路径，只补验有影响或缺少证据的部分。相同候选已有充分的独立审查时沿用结论，仍检查新意见和 CI。外部作者自述只作参考。此记录不授予启动、批准、合并权限，也不替代现有构建和交付门禁。

手动、自动和独立对话的本机 Xcode 构建与测试统一走[共享构建入口](../../.agents/scripts/README.md#构建与测试xcode-buildsh)，包括自定义参数和外部 PR。维护任务从可信本地 dev 调用，旧工作树用 `--worktree` 指定，特殊调用用 `raw`。不要直接运行裸 `xcodebuild` 绕过队列。先完成能独立运行的构建再申请桌面队列。

## 交付验证与门禁

### 必跑交付门禁

- **源码、测试、工程配置、依赖或运行时资源变更（以及 rebase/merge 合入后）**：交付前须基于最终代码树通过以下两项：
  1. **Xcode 零项目警告构建**：外部 PR 按[信任矩阵](../../.agents/skills/maintainer-inbox/references/tasks-and-verification.md#信任矩阵)审查后默认视为可信本地代码，有具体安全风险时隔离。可信本地代码优先运行 `.agents/scripts/xcode-build.sh verify`（[复用条件](../../.agents/scripts/README.md#验证复用)）。强制重验用 `verify --force`。需自定义构建或隔离风险代码时运行 `.agents/scripts/xcode-build.sh build-for-testing`（覆盖同一最终代码的 `test` 可替代；无本机签名配置时传 `CODE_SIGNING_ALLOWED=NO`），退出码须为 `0` 且 `Project warnings: 0`（涵盖项目编译警告与内嵌 SwiftLint 警告；禁止传 `EASYDICT_RELEASE_PACKAGING=YES` 绕过）。第三方依赖或工具链提示记为 `Other warnings`，可归属我方配置的新增问题一并处理。
  2. **静态预检**：运行 `.agents/scripts/agent-preflight.py`（包含已提交范围时传 `--base <ref>`），`debug_signing` 与脚本适用范围内的检查须全部通过。
- **仅修改文档或构建图外脚本**：免除 `xcodebuild` 与 `swiftlint`，只须通过 `.agents/scripts/agent-preflight.py`；脚本路径、参数或行为有变时额外运行受影响脚本入口或单元测试。

构建后检查 `Localizable.xcstrings` 的变化，修复异常条目，保留并提交 Xcode 自动产生的纯格式变动。

同一最终代码需定向测试时，优先一次 `verify -only-testing:…` 或 `test` 覆盖编译和测试，合并同一计划的用例。`verify` 要求每项筛选均有通过记录，跳过或漏跑须补验。共享编译等待超时（75）时稍后重试。交付、复审和合入后重新核对最终输入，命中时注明复用。编译记录不能代替静态预检、用例执行、真实服务、UI 或最新 PR 验收。

### 风险匹配附加验证

| 变更 | 附加运行 | 何时验证 UI |
| --- | --- | --- |
| 业务逻辑、缺陷修复 | 运行覆盖该行为的定向测试 | 用户可见结果或操作反馈有变时 |
| 新增或修改翻译服务 | 按[翻译服务验证](#翻译服务验证)执行 | 调用通过后在查询窗口核对同一服务 |
| 界面或交互 | 有覆盖该路径的现有逻辑测试时定向运行；简单或 UI 局部计算不新增长期测试，必要时一次性核对后删除 | 用本次构建逐项验证改动的交互 |
| 工程、依赖、资源 | 运行受影响测试 target 的相关用例 | 影响展示或操作时 |

常用命令、选项说明、`test-without-building`（须复用同一工作树、同一配置与同一测试计划的最终构建产物）及 `agent-preflight.py` 检查明细见 [`.agents/scripts/README.md`](../../.agents/scripts/README.md)。常规构建门禁只覆盖 Debug，Release、Archive 与签名另行验证。

### 问题复现与修复验证

1. **先对齐用户环境**。优先使用报告中的版本、构建渠道、macOS、相关设置、服务和操作步骤。未说明渠道时默认按正式版（Release）复现。记录预期与实际表现，注明无法还原的条件。
2. **修复前定位**。先在受影响版本重现。涉及编译条件、SDK 初始化、请求或时序差异时，用 Xcode 调试对应构建，结合断点、运行日志或脱敏的网络请求核对真实执行路径。若调试器会改变行为，另做脱离调试器的对照。仅 Debug 正常不能排除正式版问题。
3. **修复后复测**。在相同配置、输入和操作下重复验证，对照修复前后的现象与关键证据，再检查相关回归。例如第三方请求异常时，对比相同 Release 配置下的实际请求头名称、响应状态和译文，隐去凭据及用户内容。
4. **如实报告**。区分代码推断、他人提供的结果、本机复现、根因确认与修复验收。未复现或无法实测时，写明已验证范围、缺口和下一步。

可信代码仅需本机架构的无签名 Release 复现时可用 `.agents/scripts/xcode-build.sh release-build`，修复前后保留同一工作树及独立 Release 目录。涉及正式身份、签名或权限时按相应场景另验。使用隔离构建或独立测试环境，不覆盖、停用或修改日常正式版。涉及界面或共享状态时遵守[界面队列](#应用实例与调试会话)。

#### Release 复用 Debug 权限

- 可信代码需要录屏、辅助功能等已有授权时，优先用 Release 编译配置和 Debug 应用身份复现。该构建共享 Debug 偏好、数据和权限，先确认不会影响日常数据、数据库及钥匙串。未完成审查的外部代码及需隔离的代码禁止使用此身份、签名和授权。
- 在仓库外复制本次待测源码及工程，使用独立 DerivedData。仅在副本的 Easydict 应用 target 的 Release 设置中采用 Debug 的 `PRODUCT_NAME`、`PRODUCT_BUNDLE_IDENTIFIER`、`INFOPLIST_FILE`、`CODE_SIGN_ENTITLEMENTS` 和本机 Debug 的开发团队与签名，检查并替换 macOS SDK 专属的 Developer ID 覆盖。不要向依赖全局传入应用的 entitlements。保留 Release 优化和编译条件，禁用发布上传，不改受跟踪工程或日常 Scheme。
- 使用 `Easydict.xcodeproj`、`Easydict` scheme 和 `-configuration Release` 构建。取得队首后，比对日常 Debug 和产物的 Bundle ID、签名证书及指定要求（`codesign -dr -`）。通过实例脚本 `launch --app-path "$DD/Build/Products/Release/Easydict-debug.app"` 启动，`DD` 为独立 DerivedData 绝对路径。仅管理 `com.izual.Easydict-debug`，按下方规则恢复会话及设置后释放队列。
- 验证目标进程中相应的 `CGPreflightScreenCaptureAccess()`、`AXIsProcessTrusted()` 返回值，不自动申请或更改授权。缺权限时记录环境阻塞，不能算作未复现或据此判定反馈质量低。若问题本身涉及签名、授权流程、URL Scheme 或分发渠道，须另用对应身份和渠道验证。

## 翻译服务验证

1. **真实服务边界**：
   - 直接调用产品使用的函数和真实可用 endpoint，断言实际返回的译文或识图结果。禁止构造假登录、网络拦截桩或用模拟响应充当真实服务验收。
   - 禁止在测试代码中写入真实密钥或伪造凭据；本机密钥或 CLI 登录态仅用于可信本地验证，按信任矩阵核对服务及凭据用途。
   - 新增服务须补齐真实服务验证并在本机运行通过；修改已有服务时优先运行覆盖改动路径的现有真实用例；请求、鉴权、解析或流式路径未运行或缺少覆盖时须列为未验证缺口。
2. **本地环境计划**：需要本机凭据、本地 CLI 登录态或修改本机系统状态的 suite / `@Test` 加上 `.tags(.requiresLocalEnvironment)`（如 [千帆用例](../../EasydictTests/Service/Providers/Qianfan/QianfanServiceTests.swift)）。在 Xcode 中切到 **LocalEnvironment** 计划运行后记得切回 **Default**，或通过 `.agents/scripts/xcode-build.sh test -testPlan LocalEnvironment` 定向运行（用法见脚本 README）。
3. **实机核对**：核对测试报告中目标用例已执行通过（缺少凭据或语言包跳过计为未验证），随后在查询窗口用同一服务、输入和语言对核对译文（涉及流式输出、取消或错误提示时一并验证）。

## 界面验证与截图

### 应用实例与调试会话

- 仅运行命令行测试时，使用独立测试宿主进程（但仍共享本机偏好与系统状态，涉及共享状态须隔离并还原），不关闭用户的调试会话。
- 手动或自动化任务需运行 Debug 身份的应用时（含上述 Release 构建），统一通过 [Debug 实例管理脚本](../../.agents/scripts/README.md#debug-实例管理agent-debug-apppy) 操作。
  手动、定时和独立对话共用本机跨仓[桌面 UI 队列](../../.agents/scripts/README.md#debug-实例管理agent-debug-apppy)（同一 Mac 用户下的 Easydict、Scoco 等工作树共用）。可信本地 Debug 先准备本机签名配置，再用无额外参数的 `.agents/scripts/xcode-build.sh build` 预先构建，默认 `launch` 会核对本地应用，必要时补建。涉及系统权限时传 `launch --require-team "$TEAM_ID"` 校验本机开发团队。完成独立构建后，在接触共享偏好（如 `defaults write`）、`Easydict-debug.app`、Xcode 实例、`cua_repl` / Computer Use 或截屏前 `acquire`。退出码 75 时留队等待（优先非阻塞定时等待，避免高频轮询或长 `sleep` 死等）并按原身份重试，取得队首（退出码 0）前禁止提前操作。持有至截图、录屏、临时偏好还原、`cleanup`、原调试会话及设置还原核实完毕，最后 `release`。失败保留恢复记录。共享状态测试同样排队。
  默认授权停止已有 Debug 应用，无需另行确认。其他工作树管理的实例由原工作树清理。
  仅操作 `com.izual.Easydict-debug`，不操作正式版，不终止 XCTest 宿主或调试器。
- 验证后先还原所有临时设置（如语言切换、服务开关与配置），再执行 `cleanup`，核对原 Xcode 调试会话恢复结果并还原持久设置。

### 实测、截图与证据交付

- 用固定、脱敏输入从正常入口走通改动路径并覆盖关键边界；PR 审查涉及界面时同样按本节实测并说明覆盖与限制。
- 将脱敏截图保存在仓库外并在交付时附上；修改已有 UI 时，分别基于修改前（`base`）与最终产物在相同输入、窗口宽度和主题下采集 Before/After 对比截图（全新界面说明无修改前对照，交互时序可补录屏），注明场景、输入和结果，明确区分本次实测、单测、CI、作者截图与未验证场景。
- 修复后须用最终产物重测并重新截图；任一环节受阻时说明原因与缺失场景。

## 测试与工程文件约定

- **长期测试**仅覆盖核心业务逻辑、复杂状态、解析与并发边界、高风险回归及新增翻译服务的真实验证。
  简单修改、一次性验证和 UI 微调默认不新增测试文件或用例。
- **临时验证**优先在仓库外进行。无论通过、失败还是中止，结束时清理临时文件和工程引用。
- 功能测试验证结果、状态和事件顺序，避免用受机器负载、网络或模型初始化影响的耗时判定成败。
  性能指标单独测量。保留防止异步测试挂起的等待上限和明确的超时行为测试。
- **测试服从生产设计**。移除不适用的测试，不为测试保留冗余抽象、添加专用 hook 或分支、放宽访问权限。
  使用正常入口和轻量输入，禁止重型测试替身、网络拦截、运行时方法替换和私有反射。
- 测试目录按业务对应源码，每个测试文件聚焦一个类型或行为；跨目录复用的轻量辅助放 `EasydictTests/Support/<Domain>/`，资源放 `EasydictTests/Resources/`。并发测试存在共享资源冲突时隔离或串行（`.serialized` 仅作用于本 suite）。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时同步 `project.pbxproj`（区分工程导航器引用、target Sources 与打包资源）；只将应用运行时需要的文档加入 target。
- **Debug 签名配置**：本机 Debug 签名仅通过被忽略的 `Easydict-debug.local.xcconfig`（`BuildTools/setup-team.sh`）配置，受跟踪文件的 Debug 签名由 `debug_signing` 校验。
