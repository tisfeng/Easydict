# 构建与测试

<a id="测试与验证原则"></a>

## 选择验证

### 必跑交付门禁

每次有改动的任务完成前（含仅修改文档、脚本或配置），以及 rebase/merge 合入导致最终代码树变化后，交付前必须基于**最终代码树**通过以下门禁，不因“只改了文档”或“此前分支已验证”跳过：

1. **Xcode 编译与零项目警告**：至少运行一次实际的 `.agents/scripts/agent-xcodebuild.sh build-for-testing`（已覆盖同一次最终代码的 `test` 可等价替代；`build-for-testing` 同时编译 `Easydict` 应用与 `EasydictTests` 测试 target，之后可配合 `test-without-building` 复用产物）。
   - 无本机签名配置的工作树按 [Agent Xcode 脚本说明](../../.agents/scripts/README.md) 传入 `CODE_SIGNING_ALLOWED=NO`。
   - 必须退出码为 `0` 且 `Project warnings: 0`（涵盖项目源码编译器警告、应用/测试 target 警告及内嵌 SwiftLint 警告；禁止传 `EASYDICT_RELEASE_PACKAGING=YES` 或 `EASYDICT_AGENT_ALLOW_WARNINGS=1` 绕过检查）。第三方依赖或系统工具链提示（`Other warnings`）仍保留在日志中记录，如发现新增或可归属我方配置的问题一并处理。
2. **严格静态预检**：紧接着运行 `.agents/scripts/agent-preflight.py`（包含已提交范围时传 `--base <ref>`），确认 `swiftlint`（`lint --strict`）实际执行并通过；`swiftlint` 显示 `SKIP` 时不得视作通过。

### 风险匹配附加验证

在满足上述必跑交付门禁的基础上，按变更类型先运行以下附加验证，通过后再从正常入口验收受影响的界面：

| 变更 | 附加运行 | 何时验证 UI |
| --- | --- | --- |
| 文档、构建图外脚本 | 检查链接、锚点和语法。脚本路径、参数或行为有变时，实际运行受影响的入口 | 影响应用界面时 |
| 业务逻辑、缺陷修复 | 运行覆盖该行为的定向测试 | 用户看到的结果或操作反馈有变时 |
| 新增或修改翻译服务 | 新增服务运行专属真实服务测试；修改服务请求、鉴权或解析逻辑时运行对应真实服务用例并断言实际译文/识图结果 | 调用通过后，在查询窗口验证同一服务 |
| 界面或交互 | 有相关逻辑测试时先运行 | 用本次构建逐项验证改动的交互 |
| 工程、依赖、资源 | 运行受影响的测试 target 相关用例 | 影响展示或操作时 |

本地 Debug 使用以下入口；Release、Archive、签名等未覆盖项另行验证。测试产物复用、签名和缓存排障见 [Agent Xcode 脚本说明](../../.agents/scripts/README.md)。

```bash
.agents/scripts/agent-xcodebuild.sh build-for-testing CODE_SIGNING_ALLOWED=NO
.agents/scripts/agent-xcodebuild.sh test-without-building -only-testing:EasydictTests/UtilityFunctionsTests
.agents/scripts/agent-preflight.py          # 包含已提交范围时传 --base <ref>
```

`agent-preflight.py` 统一执行空白/冲突标记、Shell/Python 语法、JSON/`.xcstrings` 合法性与增量 key 命名、新增源码命名与文件头、Markdown 链接/锚点、受影响项目专属 Skill 测试以及 SwiftLint 检查；交付时写明哪些检查通过、失败、跳过或受阻。

## 翻译服务验证

1. 服务验收直接调用产品使用的函数，使用实际可用的 endpoint 并以本机配置访问真实服务，断言实际返回的译文、识图文本等结果。本机密钥或 CLI 登录态规则仅适用于可信本地代码（外部 PR 沿用 [维护收件箱](../../.agents/skills/maintainer-inbox/SKILL.md#验收与合并) 的隔离环境与限额测试账号边界），禁止在测试代码中写入真实密钥、伪造 endpoint 或凭据，以及用模拟响应代替真实服务结果。新增服务须有专属测试文件并在本机运行通过；修改已有服务时，先核查现有通用或定向真实用例是否覆盖改动路径并完成可执行的构建与已授权实测，确需新增或扩写再按下方规则取得授权，未获授权则明确记录自动化覆盖缺口。
2. [千帆用例](../../EasydictTests/Service/Qianfan/QianfanServiceTests.swift) 调用 `QianfanService().validate()`，检查请求成功且译文非空。对需要本机环境的 suite 或单个 `@Test` 加上 `.tags(.requiresLocalEnvironment)`。`Default` 排除该标签，`LocalEnvironment` 专门运行这些用例；在 Xcode 中通过 **Product > Test Plan > LocalEnvironment** 切换计划并运行，完成后切回 **Default**，因为 ⌘U 使用当前选中的计划。

   ```bash
   .agents/scripts/agent-xcodebuild.sh test -testPlan LocalEnvironment \
     '-only-testing:EasydictTests/QianfanServiceTests/validatesQianfanTranslation()'
   ```

3. 核对测试报告中指定用例已执行并通过。缺少凭据或语言包时记录原因，跳过计为未验证。通过后在查询窗口选择同一服务，用同一输入、源语言和目标语言核对译文。改动涉及流式输出、取消或错误提示时，再验证相应操作。

<a id="应用实例与界面验证"></a>

## 界面验证与截图

### 应用实例与调试会话

- 命令行测试使用独立测试宿主，保留用户的调试会话；共享资源冲突时隔离或串行。
- UI 验收先完成本次构建，再统一通过 [`.agents/scripts/agent-debug-app.py`](../../.agents/scripts/agent-debug-app.py) 管理 Debug 实例（仅操作 `com.izual.Easydict-debug`，绝不触碰正式版 `com.izual.Easydict`）：
  1. `status`（只读，不拉起应用）核对已有实例和 Xcode 会话归属；
  2. `stop` 停掉冲突旧实例或对应的 Xcode 调试会话（并记录原工作区以便恢复）；
  3. `launch` 从本次工作树 DerivedData 启动并校验 PID（多实例 `open -n` 仅在用户明确要求时传 `--allow-multiple`）；
  4. 测后先在界面还原临时设置，再运行 `cleanup` 退出测试实例并按需恢复先前的 Xcode 调试会话，最后恢复持久设置（如 `defaults`）。
- 归属不明、脚本停实例/启动失败或 Xcode 恢复失败时，保留现场并明确区分「未发起」「启动失败」「已启动但未确认附加」，绝不回退为 `open` 拉起脱离 Xcode 的独立进程。

### 实测、截图与证据交付

- 从正常入口用固定、脱敏的输入走通改动路径并覆盖关键边界；构建后复核工作区状态，记录对应提交或工作区状态，PR 审查使用准确的 head。
- 截取相关窗口并检查脱敏截图效果，必要对照时保持输入、窗口宽度和主题一致；截图无法证明的操作另记实测结果，交互时序可补录屏。将脱敏截图保存在仓库外并在交付时内嵌，注明场景、输入和结果，区分本次实测、单测、CI、作者截图和未验证场景。
- 修复后用最终产物重测并重新截图。任一环节受阻时，说明原因、已有证据和缺失场景。

## 测试与工程文件约定

- 除新增服务外，新增或扩写测试及其配套 fixture、mock、helper 或生产 hook 需用户明确授权；未获授权可运行、分析现有测试，并在交付时建议补充。获授权时优先扩展现有用例，避免为简单实现增加生产抽象、mock 或 hook。
- 所有进入项目测试代码的用例必须必要、紧凑、聚焦核心行为或高价值回归边界，具备长期保留价值；用于临时排查、一次性验证或复述琐碎实现细节的测试不放入仓库（临时编写的须在交付前移除）。
- 测试目录按业务对应源码，现有目录随任务渐进调整。每个文件聚焦一个类型或行为，最多一个 `@Suite`。单文件与同领域 helper 就近放置，跨目录复用的工具和 fixture 放入 `EasydictTests/Support/<Domain>/`，测试资源放入 `EasydictTests/Resources/` 对应目录。拆分时保留覆盖、标签、actor 隔离、状态恢复与串行边界。并发测试有共享资源冲突时隔离或串行执行，`.serialized` 只作用于本 suite。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时，同步 `project.pbxproj` 的 group、文件和 build phase 引用。只将应用运行时需要的文档加入 target。
