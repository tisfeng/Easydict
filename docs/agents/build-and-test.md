# 构建与测试

<a id="测试与验证原则"></a>

## 选择验证

先用命令验证改动，通过后再从正常入口验收受影响的界面。

| 变更 | 先运行 | 何时验证 UI |
| --- | --- | --- |
| 文档、构建图外脚本 | 检查链接、锚点和语法。脚本路径、参数或行为有变时，实际运行受影响的入口 | 影响应用界面时 |
| 业务逻辑、缺陷修复 | 运行覆盖该行为的定向测试；无覆盖测试时构建受影响的配置 | 用户看到的结果或操作反馈有变时 |
| 新增或修改翻译服务 | 新增服务运行专属真实服务测试；修改服务请求、鉴权或解析逻辑时运行对应真实服务用例并断言实际译文/识图结果 | 调用通过后，在查询窗口验证同一服务 |
| 界面或交互 | 有相关逻辑测试时先运行，否则构建受影响的配置 | 用本次构建逐项验证改动的交互 |
| 工程、依赖、资源 | 构建受影响的配置。涉及测试 target 时运行相关测试 | 影响展示或操作时 |

本地 Debug 使用以下入口。同配置的测试通过即可覆盖编译检查，Release、Archive、签名等未覆盖项另行验证。测试产物复用、签名和缓存排障见 [Agent Xcode 脚本说明](../../.agents/scripts/README.md)。

```bash
.agents/scripts/agent-xcodebuild.sh build
.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests
```

每次变更按状态运行空白与冲突标记检查（未暂存用 `git diff --check`，已暂存用 `git diff --cached --check`，已提交用 `git diff --check <base> <head>`，新增未跟踪文件纳入交付检查）。Shell 脚本用 `bash -n`，Python 脚本用项目实际解释器做无落盘语法检查（如内存 `compile()`），JSON 和 `.xcstrings` 用 `jq -e .`。交付时写明哪些检查通过、失败、跳过或受阻。

## 翻译服务验证

1. 服务验收直接调用产品使用的函数，使用实际可用的 endpoint 并以本机配置访问真实服务，断言实际返回的译文、识图文本等结果。密钥或 CLI 登录态从本机读取，禁止在测试代码中写入真实密钥、伪造 endpoint 或凭据，以及用模拟响应代替真实服务结果。新增服务须有专属测试文件，并在本机运行通过。
2. [千帆用例](../../EasydictTests/Service/Qianfan/QianfanServiceTests.swift) 调用 `QianfanService().validate()`，检查请求成功且译文非空。对需要本机环境的 suite 或单个 `@Test` 加上 `.tags(.requiresLocalEnvironment)`。`Default` 排除该标签，`LocalEnvironment` 专门运行这些用例；在 Xcode 中通过 **Product > Test Plan > LocalEnvironment** 切换计划并运行，完成后切回 **Default**，因为 ⌘U 使用当前选中的计划。

   ```bash
   .agents/scripts/agent-xcodebuild.sh test -testPlan LocalEnvironment \
     '-only-testing:EasydictTests/QianfanServiceTests/validatesQianfanTranslation()'
   ```

3. 核对测试报告中指定用例已执行并通过。缺少凭据或语言包时记录原因，跳过计为未验证。通过后在查询窗口选择同一服务，用同一输入、源语言和目标语言核对译文。改动涉及流式输出、取消或错误提示时，再验证相应操作。

<a id="应用实例与界面验证"></a>

## 界面验证与截图

- 命令行测试使用独立测试宿主，保留用户的调试会话；测试或宿主涉及同一偏好、文件、全局快捷键等共享资源时隔离或串行（确需先停止原 Xcode 调试会话时，遵循下方启停与恢复规则）。
- UI 验收先完成本次构建，再按 bundle ID（`com.izual.Easydict-debug`）、产物路径、PID 和实例数核对已有 Debug 实例；确认目标归属后无需询问即可停止旧实例（操作限于目标 Debug 实例及其调试会话，不影响正式版 `com.izual.Easydict`、Xcode 本体或无关进程）。未附加调试器时正常退出目标实例；由 Xcode 调试（含 Run 与手动 Attach）时先核对会话对应的 PID，再通过对应调试会话的 **Product > Stop**（或已确认匹配目标 PID 的 Xcode 停止操作）停止。通过无启动副作用的进程查询确认旧进程完全退出后，按本次构建产物路径（默认从本次成功构建日志的 `DerivedData:` 定位 `Build/Products/Debug/Easydict-debug.app`）启动并记录新实例 PID 与可执行文件路径，复核进程并区分测试宿主与应用实例。
- 目标或会话归属不明、Xcode 停止操作不可用、旧实例未退出或自动化异常时，暂停启动、保留现场，仅通过不会拉起应用的进程查询排查，并继续其余可执行的验证。多实例启动（`open -n`）须用户明确要求。
- 从正常入口用固定、脱敏的输入走通改动路径并覆盖关键边界；构建后复核工作区状态，记录对应提交或工作区状态，PR 审查使用准确的 head。截取相关窗口并检查脱敏截图效果，必要对照时保持输入、窗口宽度和主题一致；截图无法证明的操作另记实测结果，交互时序可补录屏。将脱敏截图保存在仓库外并在交付时内嵌，注明场景、输入和结果，区分本次实测、单测、CI、作者截图和未验证场景。修复后用最终产物重测并重新截图。
- 验收或冲突测试结束后，先在退出前还原需通过界面恢复的临时设置，再退出本任务启动的测试实例，并通过无启动副作用的进程查询确认进程已退出，随后恢复外部修改的持久设置（如 `defaults`）。若本任务此前停止了用户的 Xcode 调试会话，需在同一 `Easydict` Xcode 工作区默认通过 **Product > Run**（或对应工作区的 Xcode `run`）编译并运行最新代码以恢复调试会话；测试前 Xcode 未运行实例时不凭空启动。若目标工作区归属不明、缺少自动化权限或 Xcode 启动失败，绝不回退为 `open` 拉起脱离 Xcode 的独立进程，在交付中说明未自动重启并交由用户手动运行。
- 任一环节受阻时，说明原因、已有证据和缺失场景。

## 测试与工程文件约定

- 除新增服务外，新增或扩写测试及其配套 fixture、mock、helper 或生产 hook 需用户明确授权；未获授权可运行、分析现有测试，并在交付时建议补充。获授权时优先扩展现有用例，避免为简单实现增加生产抽象、mock 或 hook。所有进入项目测试代码的用例必须必要、紧凑、聚焦核心行为或高价值回归边界，具备长期保留价值；用于临时排查、一次性验证或复述琐碎实现细节的测试不放入仓库（临时编写的须在交付前移除）。
- 测试目录按业务对应源码，现有目录随任务渐进调整。每个文件聚焦一个类型或行为，最多一个 `@Suite`。单文件与同领域 helper 就近放置，跨目录复用的工具和 fixture 放入 `EasydictTests/Support/<Domain>/`，测试资源放入 `EasydictTests/Resources/` 对应目录。拆分时保留覆盖、标签、actor 隔离、状态恢复与串行边界。并发测试有共享资源冲突时隔离或串行执行，`.serialized` 只作用于本 suite。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时，同步 `project.pbxproj` 的 group、文件和 build phase 引用。只将应用运行时需要的文档加入 target。
