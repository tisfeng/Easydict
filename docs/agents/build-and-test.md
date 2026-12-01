# 构建与测试

<a id="测试与验证原则"></a>

## 选择验证

先用命令验证改动，通过后再从正常入口验收受影响的界面。

| 变更 | 先运行 | 何时验证 UI |
| --- | --- | --- |
| 文档、脚本 | 检查链接、锚点和语法。脚本路径、参数或行为有变时，实际运行受影响的入口 | 影响应用界面时 |
| 业务逻辑、缺陷修复 | 运行覆盖该行为的定向测试 | 用户看到的结果或操作反馈有变时 |
| 新增或修改翻译服务 | 从代码直接调用受影响的服务，断言真实翻译结果 | 调用通过后，在查询窗口验证同一服务 |
| 界面或交互 | 有相关逻辑测试时先运行，否则构建受影响的配置 | 用本次构建逐项验证改动的交互 |
| 工程、依赖、资源 | 构建受影响的配置。涉及测试 target 时运行相关测试 | 影响展示或操作时 |

本地 Debug 使用以下入口。同配置的测试通过即可覆盖编译检查。测试产物复用、签名和缓存排障见 [Xcode 脚本说明](../../scripts/xcode/README.md)。

```bash
scripts/xcode/agent-xcodebuild.sh build
scripts/xcode/agent-xcodebuild.sh test -only-testing:EasydictTests/UtilityFunctionsTests
```

每次变更运行 `git diff --check`。Shell 脚本用 `bash -n`，JSON 和 `.xcstrings` 用 `jq -e .`。交付时写明哪些检查通过、失败、跳过或受阻。

## 翻译服务验证示例

1. 服务验收直接调用产品使用的函数，以本机配置访问真实服务，断言实际返回的译文、识图文本等结果。密钥或 CLI 登录态从本机读取。新增服务须有专属测试文件，并在本机运行通过。
2. [千帆用例](../../EasydictTests/Service/Qianfan/QianfanServiceTests.swift) 调用 `QianfanService().validate()`，检查请求成功且译文非空。对需要本机环境的 suite 或单个 `@Test` 加上 `.tags(.requiresLocalEnvironment)`。`Default` 排除该标签，`LocalEnvironment` 专门运行这些用例。

   ```bash
   scripts/xcode/agent-xcodebuild.sh test -testPlan LocalEnvironment \
     '-only-testing:EasydictTests/QianfanServiceTests/validatesQianfanTranslation()'
   ```

3. 核对测试报告中指定用例已执行并通过。缺少凭据或语言包时记录原因，跳过计为未验证。通过后在查询窗口选择同一服务，用同一输入、源语言和目标语言核对译文。改动涉及流式输出、取消或错误提示时，再验证相应操作。

<a id="应用实例与界面验证"></a>

## 界面验证与截图

- 命令行测试使用独立测试宿主，保留用户的调试会话。UI 验收前核对 Debug 应用的 bundle ID、产物路径、PID 和实例数。需要替换时，停止已确认的旧 Debug 实例或其调试会话，确认退出后启动并核对本次产物。实例不明时先排查，多实例启动须用户明确要求。
- 从正常入口用固定、脱敏的输入走通改动路径。记录对应提交或工作区状态，PR 审查使用准确的 head。将关键截图保存在仓库外并在交付时内嵌，注明场景、输入和结果。交互时序可补录屏，修复后用最终产物重验。
- 验收结束后退出本任务启动的实例，恢复临时设置。若需恢复原应用，按原路径启动并确认。受阻时说明缺失场景与已有证据。

## 测试与工程文件约定

- 除新增服务外，新增或扩写测试及其配套 fixture、mock、helper 或生产 hook 需用户明确授权。优先复用现有用例。
- 测试目录按业务对应源码。每个文件聚焦一个类型或行为，最多一个 `@Suite`。helper 和资源就近放置，跨目录复用的工具放入 `EasydictTests/Support/<Domain>/`。拆分时保留标签、actor 隔离与状态恢复。并发测试有共享资源冲突时隔离或串行执行，`.serialized` 只作用于本 suite。
- 增删或移动 Xcode 管理的源码、测试或运行时资源时，同步 `project.pbxproj` 的 group、文件和 build phase 引用。只将应用运行时需要的文档加入 target。
