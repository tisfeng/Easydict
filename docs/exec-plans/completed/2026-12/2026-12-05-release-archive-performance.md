# 加速 Easydict 发布归档与公证

- 状态：completed
- 创建日期：2026-12-05
- 负责人：Codex
- 关联 Issue/PR：无

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

2.28.0 Draft 的归档遇到冷依赖下载，公证上传与 Sentry 争用上行，Sparkle 签名需要交互授权。

## 目标与范围

- 目标结果：Release 归档自动预热依赖，优化公证与符号上传顺序，使用现有 Sparkle 密钥实现非交互签名，实测 Release CAS 收益。
- 允许修改路径：`.agents/skills/release-easydict/`、`.agents/scripts/`、相关 Xcode 构建阶段、发布指南、本计划与 history。现有 Sparkle 密钥的受限文件位于仓库外。
- 同任务 history：`docs/histories/2026-12/2026-12-05-release-archive-performance.md`
- 用户限制：2.28.0 保持在 GitHub 草稿阶段。
- 非目标：更换 Sparkle 签名密钥、重建草稿、修改远端 Git 引用或公开发布。
- 验收标准：本地流程和签名验证通过，同一源码的 Release Archive 有可核对的 CAS 计数和对照耗时。

## 工作计划

1. 用 2.28.0 冻结源码准备隔离的 Release 基准。
2. 接入依赖预热、网络与符号上传顺序，并配置 Sparkle 非交互签名。
3. 实测有无 CAS 的归档，对结果审查，完成验证和记录。

## 风险与决策

- 性能对照保持双架构、Developer ID 签名和依赖修订一致。公证和符号网络上传在测量之外。
- 复用已有 Sparkle 密钥并验证生成签名。凭据只留在仓库外的受限目录。

## 进度

- [x] 核对现有发布实现和 2.28.0 冻结状态。
- [x] 完成发布流程修复并验证。
- [x] 完成 Release CAS 性能对照。

## 验证

- 现有 GitHub 草稿仅作只读参照。基准使用本机隔离目录。
- 真实 Release 双架构归档三轮均通过签名验证。关闭 CAS 为 `565.09s`，空 CAS 为 `424.57s` 和 `0/3597`，热 CAS 为 `109.12s` 和 `3597/3597`。
- 正常 appcast 生成入口通过文件签名，签名与原草稿 ZIP 完全一致。隔离 App 公证首次提交被 Apple 接受，staple 与 Gatekeeper 检查均通过，耗时 `226.76s`。
- 发布工具 81 项测试、初次归档及 clean 回退预热验证、Sentry 阶段顺序、Xcode 工程和工作流校验通过。

## 完成条件

- 发布脚本、密钥、Release 实测与代码审查已验证。基准计数及计时保留在 `.tmp/release/archive-cas-study/benchmark.json`。
