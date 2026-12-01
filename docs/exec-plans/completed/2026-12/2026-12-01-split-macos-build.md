# 将 PR 构建与 Swift CodeQL 分开

- 状态：completed
- 创建日期：2026-12-01
- 负责人：Codex
- 关联 Issue/PR：[PR #1427](https://github.com/tisfeng/Easydict/pull/1427)

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

dev 的必需检查 Analyze (swift) 同时承担编译与安全扫描。CodeQL 的跟踪模式在当前 Apple 工具链上存在兼容性警告。

## 目标与范围

- 目标结果：每个面向 dev 或 main 的 PR 在 Xcode 27 编译 Easydict。Swift CodeQL 按周及手动执行。
- 允许修改路径：两个 GitHub Actions 工作流、本计划及配套 history。
- 同任务 history：`docs/histories/2026-12/2026-12-01-split-macos-build.md`
- 用户限制：使用现行工具链和项目图标。
- 非目标：应用源码、Ruby 依赖、其他分支保护设置。
- 验收标准：真实 PR 构建成功后，以 Build (macOS) 替换 dev 的 Analyze (swift)，保留 GitGuardian 及严格模式。

## 工作计划

1. 拆分两个工作流，验证事件、权限与构建命令。
2. 提交变更，创建 PR，核对实际构建。
3. 新检查通过后切换并读回 dev 必需检查。

## 风险与决策

- 周扫拉长发现问题的时间。保留手动触发及现有跟踪构建设置。
- 在新检查通过前保留原有分支保护；旧 PR 需要收到新的 PR 事件才能生成新检查。

## 进度

- [x] 在 PR 上运行独立构建。
- [x] 核实线上构建及分支保护切换。

## 验证

- 两个工作流的事件和内嵌 shell 校验通过，本机 Xcode 27.2 的 arm64 Debug 构建通过。
- [PR 构建](https://github.com/tisfeng/Easydict/actions/runs/46616200947/job/142533833393) 的 Build Easydict 步骤通过，任务耗时 12 分 42 秒。
- 更新后独立读取 dev 分支保护，确认严格模式启用，必需检查为 GitGuardian Security Checks 和 Build (macOS)。

## 完成条件

- 完成范围内的工作流改动和线上切换，记录可复核结果。
