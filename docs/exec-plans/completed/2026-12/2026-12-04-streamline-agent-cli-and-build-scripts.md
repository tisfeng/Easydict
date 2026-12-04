# 简化 Agent CLI 环境与构建脚本

- 状态：completed
- 创建日期：2026-12-04
- 负责人：Unknown
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

维护检查发现构建脚本重复调用自动清理，Codex 与 Copilot 重复合并 PATH。构建脚本说明和 Copilot 凭据指南也有需要修正的描述。

## 目标与范围

- 目标结果：共用 PATH 合并逻辑，合并自动清理调用，更新构建脚本说明和中英文 Copilot 指南。
- 允许修改路径：`.agents/scripts/`、两个 CLI 服务的环境实现、`Swift/Utility/Environment/`、对应单测的调用引用、Xcode 工程和相关文档。
- 同任务 history：`docs/histories/2026-12/2026-12-04-streamline-agent-cli-and-build-scripts.md`
- 用户限制：执行本轮维护检查列出的五项建议。
- 非目标：调整 CLI 认证、Xcode 清理规则或用户界面。
- 验收标准：PATH 优先级及去重规则一致，预热与清理顺序一致，文档与实现匹配。

## 工作计划

1. 修改构建脚本、PATH 合并实现和文档。
2. 运行脚本入口检查、场景验证和现有 Swift 定向测试。
3. 审查最终差异，记录并归档，创建本地提交。

## 风险与决策

- 自动清理保留在 DerivedData 锁内，构建时在预热后运行，复用测试产物时仍可清理。
- 共用逻辑只处理 PATH。CLI 服务各自管理环境变量和认证。

## 进度

- [x] 实施修改。
- [x] 验证并审查。
- [x] 完成记录并归档。

## 验证

- Shell、Python 语法、Xcode 工程格式和相对文档链接检查通过。
- 在临时目录重跑构建脚本曾有的 18 项单测。对照基线检查 25 种入口和清理设置组合，并实测目录锁冲突的退出状态。
- 首次 Xcode 验证缺少签名描述文件。按构建指南加 `CODE_SIGNING_ALLOWED=NO` 重跑，`CodexCLIRunnerEnvironmentTests` 和 `GitHubCopilotServiceTests` 共 20 项通过。
- 按任务基线 `58b53d5a8` 审查最终代码差异，未发现需要修复的问题。
- 真实 Codex 和 Copilot 服务请求未纳入本次定向测试。

## 完成条件

- 验证脚本场景和现有定向 Swift 测试，完成差异审查并记录结果。
