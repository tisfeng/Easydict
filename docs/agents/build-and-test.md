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

每次变更运行 `git diff --check`。Shell 脚本用 `bash -n`，JSON 和 `.xcstrings` 用 `jq -e .`。交付时写明哪些检查通过、失败、跳过或受阻。

## 翻译服务验证示例

1. 服务验收直接调用产品使用的函数，使用实际可用的 endpoint 并以本机配置访问真实服务，断言实际返回的译文、识图文本等结果。密钥或 CLI 登录态从本机读取，禁止在测试代码中写入真实密钥、伪造 endpoint 或凭据，以及用模拟响应代替真实服务结果。新增服务须有专属测试文件，并在本机运行通过。
2. [千帆用例](../../EasydictTests/Service/Qianfan/QianfanServiceTests.swift) 调用 `QianfanService().validate()`，检查请求成功且译文非空。对需要本机环境的 suite 或单个 `@Test` 加上 `.tags(.requiresLocalEnvironment)`。`Default` 排除该标签，`LocalEnvironment` 专门运行这些用例；在 Xcode 中通过 **Product > Test Plan > LocalEnvironment** 切换计划并运行，完成后切回 **Default**，因为 ⌘U 使用当前选中的计划。

   ```bash
   .agents/scripts/agent-xcodebuild.sh test -testPlan LocalEnvironment \
     '-only-testing:EasydictTests/QianfanServiceTests/validatesQianfanTranslation()'
   ```

3. 核对测试报告中指定用例已执行并通过。缺少凭据或语言包时记录原因，跳过计为未验证。通过后在查询窗口选择同一服务，用同一输入、源语言和目标语言核对译文。改动涉及流式输出、取消或错误提示时，再验证相应操作。

<a id="应用实例与界面验证"></a>

## 界面验证与截图

- 命令行测试使用独立测试宿主，保留用户的调试会话。
- UI 验收先完成本次构建，再按 bundle ID（`com.izual.Easydict-debug`）、产物路径、PID 和实例数核对已有的 Debug 实例。
  确认目标后可直接退出旧实例。若它正在由 Xcode 调试，在对应调试会话中用 **Product > Stop** 停止。操作限于目标 Debug 实例及其调试会话。
  确认旧进程完全退出后，按本次构建产物的路径启动并复核进程。区分测试宿主与应用实例。目标不明、旧实例未退出或自动化异常时，
  暂停启动，继续查询进程并完成其余可执行的验证。多实例启动（`open -n`）须用户明确要求。
- 从正常入口用固定、脱敏的输入走通改动路径并覆盖关键边界；记录对应提交或工作区状态，PR 审查使用准确的 head。截取相关窗口并检查脱敏截图效果，必要对照时保持输入、窗口宽度和主题一致；截图无法证明的操作另记实测结果，交互时序可补录屏。将脱敏截图保存在仓库外并在交付时内嵌，注明场景、输入和结果，区分本次实测、单测、CI、作者截图和未验证场景。修复后用最终产物重测并重新截图。
- 验收结束后退出本任务启动的测试实例，确认进程已退出，并恢复临时设置。原 Debug 应用交由用户在 Xcode 中重新运行。
  受阻时说明原因、已有证据和缺失场景。

## 测试与工程文件约定

- 除新增服务外，新增或扩写测试及其配套 fixture、mock、helper 或生产 hook 需用户明确授权；未获授权可运行、分析现有测试，并在交付时建议补充。获授权时优先扩展现有用例，避免为简单实现增加生产抽象、mock 或 hook。
- 测试目录按业务对应源码，现有目录随任务渐进调整。每个文件聚焦一个类型或行为，最多一个 `@Suite`。单文件与同领域 helper 就近放置，跨目录复用的工具和 fixture 放入 `EasydictTests/Support/<Domain>/`，测试资源放入 `EasydictTests/Resources/` 对应目录。拆分时保留覆盖、标签、actor 隔离、状态恢复与串行边界。并发测试有共享资源冲突时隔离或串行执行，`.serialized` 只作用于本 suite。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时，同步 `project.pbxproj` 的 group、文件和 build phase 引用。只将应用运行时需要的文档加入 target。
