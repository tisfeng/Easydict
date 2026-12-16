# 构建与测试

<a id="测试与验证原则"></a>

## 交付验证与门禁

### 必跑交付门禁

- **源码、测试、工程配置、依赖或运行时资源变更（以及 rebase/merge 合入后）**：交付前须基于最终代码树通过以下两项：
  1. **Xcode 零项目警告构建**：运行 `.agents/scripts/agent-xcodebuild.sh build-for-testing`（覆盖同一最终代码的 `test` 可替代；无本机签名配置时传 `CODE_SIGNING_ALLOWED=NO`），退出码须为 `0` 且 `Project warnings: 0`（涵盖项目编译警告与内嵌 SwiftLint 警告；禁止传 `EASYDICT_RELEASE_PACKAGING=YES` 绕过）。第三方依赖或工具链提示记为 `Other warnings`，可归属我方配置的新增问题一并处理。
  2. **静态预检**：运行 `.agents/scripts/agent-preflight.py`（包含已提交范围时传 `--base <ref>`），`debug_signing` 与脚本适用范围内的检查须全部通过。
- **仅修改文档或构建图外脚本**：免除 `xcodebuild` 与 `swiftlint`，只须通过 `.agents/scripts/agent-preflight.py`；脚本路径、参数或行为有变时额外运行受影响脚本入口或单元测试。

### 风险匹配附加验证

| 变更 | 附加运行 | 何时验证 UI |
| --- | --- | --- |
| 业务逻辑、缺陷修复 | 运行覆盖该行为的定向测试 | 用户可见结果或操作反馈有变时 |
| 新增或修改翻译服务 | 按[翻译服务验证](#翻译服务验证)执行 | 调用通过后在查询窗口核对同一服务 |
| 界面或交互 | 有覆盖该路径的现有逻辑测试时定向运行；简单或 UI 局部计算不新增长期测试，必要时一次性核对后删除 | 用本次构建逐项验证改动的交互 |
| 工程、依赖、资源 | 运行受影响测试 target 的相关用例 | 影响展示或操作时 |

常用命令、选项说明、`test-without-building`（须复用同一工作树、同一配置与同一测试计划的最终构建产物）及 `agent-preflight.py` 检查明细见 [`.agents/scripts/README.md`](../../.agents/scripts/README.md)。本地验证只覆盖 Debug 构建与测试，Release、Archive 与签名另行验证。

## 翻译服务验证

1. **真实服务边界**：
   - 直接调用产品使用的函数和真实可用 endpoint，断言实际返回的译文或识图结果。禁止构造假登录、网络拦截桩或用模拟响应充当真实服务验收。
   - 禁止在测试代码中写入真实密钥或伪造凭据；本机密钥或 CLI 登录态仅用于可信本地验证（外部 PR 沿用 [维护收件箱](../../.agents/skills/maintainer-inbox/SKILL.md#验收与合并) 的隔离与限额边界）。
   - 新增服务须补齐真实服务验证并在本机运行通过；修改已有服务时优先运行覆盖改动路径的现有真实用例；请求、鉴权、解析或流式路径未运行或缺少覆盖时须列为未验证缺口。
2. **本地环境计划**：需要本机凭据、本地 CLI 登录态或修改本机系统状态的 suite / `@Test` 加上 `.tags(.requiresLocalEnvironment)`（如 [千帆用例](../../EasydictTests/Service/Qianfan/QianfanServiceTests.swift)）。在 Xcode 中切到 **LocalEnvironment** 计划运行后记得切回 **Default**，或通过 `.agents/scripts/agent-xcodebuild.sh test -testPlan LocalEnvironment` 定向运行（用法见脚本 README）。
3. **实机核对**：核对测试报告中目标用例已执行通过（缺少凭据或语言包跳过计为未验证），随后在查询窗口用同一服务、输入和语言对核对译文（涉及流式输出、取消或错误提示时一并验证）。

## 界面验证与截图

### 应用实例与调试会话

- 仅运行命令行测试时，使用独立测试宿主进程（但仍共享本机偏好与系统状态，涉及共享状态须隔离并还原），不关闭用户的调试会话。
- 手动或自动化任务需运行应用时，统一通过 [Debug 实例管理脚本](../../.agents/scripts/README.md#debug-实例管理agent-debug-apppy) 操作。
  手动、定时和独立对话共用[界面队列](../../.agents/scripts/README.md#debug-实例管理agent-debug-apppy)。先完成独立构建，再在接触共享设置、Xcode 实例或 Computer Use 前 acquire。退出码 75 时留队等待并按原身份重试，禁止提前操作。持有至截图、录屏、cleanup、原调试会话及设置还原核实完毕，最后 release。失败保留恢复记录。共享状态测试同样排队。
  默认授权停止已有 Debug 应用，无需另行确认。其他工作树管理的实例由原工作树清理。
  仅操作 `com.izual.Easydict-debug`，不操作正式版，不终止 XCTest 宿主或调试器。
- 验证后先在界面还原临时设置，再执行 `cleanup`，核对原 Xcode 调试会话恢复结果并还原持久设置。

### 实测、截图与证据交付

- 用固定、脱敏输入从正常入口走通改动路径并覆盖关键边界；PR 审查涉及界面时同样按本节实测并说明覆盖与限制。
- 将脱敏截图保存在仓库外并在交付时附上（对照场景保持输入、窗口宽度和主题一致；交互时序可补录屏），注明场景、输入和结果，明确区分本次实测、单测、CI、作者截图与未验证场景。
- 修复后须用最终产物重测并重新截图；任一环节受阻时说明原因与缺失场景。

## 测试与工程文件约定

- **长期测试**仅覆盖核心业务逻辑、复杂状态、解析与并发边界、高风险回归及新增翻译服务的真实验证。
  简单修改、一次性验证和 UI 微调默认不新增测试文件或用例。
- **临时验证**优先在仓库外进行。无论通过、失败还是中止，结束时清理临时文件和工程引用。
- **测试服从生产设计**。移除不适用的测试，不为测试保留冗余抽象、添加专用 hook 或分支、放宽访问权限。
  使用正常入口和轻量输入，禁止重型测试替身、网络拦截、运行时方法替换和私有反射。
- 测试目录按业务对应源码，每个测试文件聚焦一个类型或行为；跨目录复用的轻量辅助放 `EasydictTests/Support/<Domain>/`，资源放 `EasydictTests/Resources/`。并发测试存在共享资源冲突时隔离或串行（`.serialized` 仅作用于本 suite）。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时同步 `project.pbxproj`（区分工程导航器引用、target Sources 与打包资源）；只将应用运行时需要的文档加入 target。
- **Debug 签名配置**：本机 Debug 签名仅通过被忽略的 `Easydict-debug.local.xcconfig`（`scripts/setup-team.sh`）配置，受跟踪文件的 Debug 签名由 `debug_signing` 校验。
