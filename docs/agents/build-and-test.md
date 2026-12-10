# 构建与测试

<a id="测试与验证原则"></a>

## 交付验证与门禁

### 必跑交付门禁

- **源码、测试、工程配置、依赖或运行时资源变更（以及 rebase/merge 合入后）**：交付前须基于最终代码树通过以下两项：
  1. **Xcode 零项目警告构建**：运行 `.agents/scripts/agent-xcodebuild.sh build-for-testing`（覆盖同一最终代码的 `test` 可替代；无本机签名配置时传 `CODE_SIGNING_ALLOWED=NO`），退出码须为 `0` 且 `Project warnings: 0`（涵盖项目编译警告与内嵌 SwiftLint 警告；禁止传 `EASYDICT_RELEASE_PACKAGING=YES` 绕过）。第三方依赖或工具链提示记为 `Other warnings`，可归属我方配置的新增问题一并处理。
  2. **静态预检**：运行 `.agents/scripts/agent-preflight.py`（包含已提交范围时传 `--base <ref>`），且 `swiftlint` 须实际运行通过（不得 `SKIP`）。
- **仅修改文档或构建图外脚本**：免除 `xcodebuild`，只须通过 `.agents/scripts/agent-preflight.py`；脚本路径、参数或行为有变时额外运行受影响脚本入口或单元测试。

### 风险匹配附加验证

| 变更 | 附加运行 | 何时验证 UI |
| --- | --- | --- |
| 业务逻辑、缺陷修复 | 运行覆盖该行为的定向测试 | 用户可见结果或操作反馈有变时 |
| 新增或修改翻译服务 | 新增服务跑专属真实服务测试；修改请求、鉴权或解析逻辑时跑对应真实服务用例 | 调用通过后在查询窗口核对同一服务 |
| 界面或交互 | 先跑相关逻辑测试 | 用本次构建逐项验证改动的交互 |
| 工程、依赖、资源 | 运行受影响测试 target 的相关用例 | 影响展示或操作时 |

```bash
.agents/scripts/agent-xcodebuild.sh build-for-testing CODE_SIGNING_ALLOWED=NO
.agents/scripts/agent-xcodebuild.sh test-without-building -only-testing:EasydictTests/UtilityFunctionsTests
.agents/scripts/agent-preflight.py          # 包含已提交范围时传 --base <ref>
```

脚本选项、DerivedData 复用及 `agent-preflight.py` 检查明细见 [`.agents/scripts/README.md`](../../.agents/scripts/README.md)。本地验证只覆盖 Debug 构建与测试，Release、Archive 与签名另行验证。

## 翻译服务验证

1. **真实服务边界**：
   - 直接调用产品使用的函数和真实可用 endpoint，断言实际返回的译文或识图结果，不用模拟响应替代真实结果。
   - 禁止在测试代码中写入真实密钥或伪造凭据；本机密钥或 CLI 登录态仅用于可信本地验证（外部 PR 沿用 [维护收件箱](../../.agents/skills/maintainer-inbox/SKILL.md#验收与合并) 的隔离与限额边界）。
   - 新增服务须有专属测试文件并在本机运行通过；修改已有服务时优先运行覆盖改动路径的现有真实用例，未运行或缺少覆盖时明确记录缺口。
2. **本地环境计划**：需要本机凭据或登录态的 suite / `@Test` 加上 `.tags(.requiresLocalEnvironment)`（如 [千帆用例](../../EasydictTests/Service/Qianfan/QianfanServiceTests.swift)）。在 Xcode 中切到 **LocalEnvironment** 计划运行后记得切回 **Default**（⌘U 复用当前选中计划），或运行：

   ```bash
   .agents/scripts/agent-xcodebuild.sh test -testPlan LocalEnvironment \
     '-only-testing:EasydictTests/QianfanServiceTests/validatesQianfanTranslation()'
   ```

3. **实机核对**：核对测试报告中目标用例已执行通过（缺少凭据或语言包跳过计为未验证），随后在查询窗口用同一服务、输入和语言对核对译文（涉及流式输出、取消或错误提示时一并验证）。

<a id="应用实例与界面验证"></a>

## 界面验证与截图

### 应用实例与调试会话

- 命令行测试使用独立测试宿主，保留用户的调试会话。
- 需要运行应用进行测试或 UI 验收时，统一通过 [`.agents/scripts/agent-debug-app.py`](../../.agents/scripts/agent-debug-app.py) 管理 Debug 实例（仅操作 `com.izual.Easydict-debug`，绝不触碰正式版 `com.izual.Easydict`）：先运行 `status` 核对归属；若确认 Xcode 已有调试会话或冲突 Debug 实例在运行，**默认已授权直接执行 `stop` 停止，无需询问用户确认**；随后 `launch` 从本次工作树 DerivedData 启动并校验 PID（多实例仅在用户明确要求时传 `--allow-multiple`）；验证完成后先在界面还原临时设置，再运行 `cleanup` 退出测试实例并由 Xcode 恢复原调试会话，最后恢复持久设置。
- 仅在归属不明或脚本启停/恢复失败时保留现场并如实报告，不回退为 bare `open` 拉起脱离管理的进程。

### 实测、截图与证据交付

- 用固定、脱敏输入从正常入口走通改动路径并覆盖关键边界；PR 审查涉及界面时同样按本节实测并说明覆盖与限制。
- 将脱敏截图保存在仓库外并在交付时附上（对照场景保持输入、窗口宽度和主题一致；交互时序可补录屏），注明场景、输入和结果，明确区分本次实测、单测、CI、作者截图与未验证场景。
- 修复后须用最终产物重测并重新截图；任一环节受阻时说明原因与缺失场景。

## 测试与工程文件约定

- **测试服从生产设计**：测试是次要且应谨慎精简的；绝不为了保留既有测试或兼容历史测试假设而在生产代码中维持冗余抽象、协调层或过渡封装。重构精简生产设计时，同步精简、改写或删除不再适用的旧测试。
- **长期测试文件准入**：仅针对核心业务逻辑、复杂状态/解析/并发边界、高风险回归（以及新增翻译服务的专属真实服务测试）新增或扩充长期测试文件。
- **避免污染代码空间**：简单直白的实现、低级算术/胶水代码，以及涉及 UI 布局、展示或交互的局部计算，避免新增长期测试文件；禁止编造凑数或仅测琐碎 getter/常量的低价值测试。
- **一次性临时测试**：对上述简单或 UI 相关改动，若确需通过自动化用例核对边界，允许在验证阶段添加一次性临时测试文件（或临时用例）运行，验证通过后立即删除并还原工程文件（如 `project.pbxproj`）中的临时条目，不得随提交保留在仓库中。
- 引入生产代码测试 hook 或重型 mock/fixture 基础设施前须先征得用户确认。
- 测试目录按业务对应源码，每个文件聚焦一个类型或行为（最多一个 `@Suite`）；跨目录复用的辅助工具放 `EasydictTests/Support/<Domain>/`，资源放 `EasydictTests/Resources/`。并发测试存在共享资源冲突时隔离或串行（`.serialized` 仅作用于本 suite）。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时同步 `project.pbxproj`；只将应用运行时需要的文档加入 target。
