# 简化 Sentry 符号上传回 Xcode 并修复发布脚本审查发现

- 状态：completed
- 创建日期：2026-12-06
- 负责人：Antigravity
- 关联 Issue/PR：无

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

交叉审查与方案评估确认，把 Sentry 符号上传拆分到发布脚本引入了工程与 Skill 耦合、`cleanup` 误删待补传 dSYM（R-01）、`symbols` 与清理/替换锁序冲突（R-02）以及普通 Release 构建无凭据时的告警退化（R-06）。同时还存在大小写代理变量与 `*` 覆盖（R-04）、Sparkle 密钥文件未检 macOS ACL（R-05）、CAS 逐任务诊断日志膨胀（G-01）、CAS 开关校验滞后（G-02）、`prewarm-source-packages.py` 参数与 peer root 防护不一致（G-03）及测试覆盖缺口（R-07）。

## 目标与范围

- 目标结果：按路线 2 将 Sentry 符号上传简化回 `Easydict.xcodeproj` 的 `Upload Debug Symbols to Sentry` Build Phase，从 `release-easydict` 移除 `sentry_steps` / `symbols` / `upload-dsym.sh`，并修复全部已对齐的 P2/P3 问题与补充测试。
- 允许修改路径：`Easydict.xcodeproj/project.pbxproj`（仅限 `Upload Debug Symbols to Sentry` 阶段）、`.agents/skills/release-easydict/`、`.agents/scripts/prewarm-source-packages.py`、`.agents/skills/release-easydict/references/release-workflow.md`、`docs/releases/easydict.md`、本计划与 history（另按批准更新 `~/.gemini/GEMINI.md`）。
- 同任务 history：`docs/histories/2026-12/2026-12-06-simplify-release-sentry-and-harden-scripts.md`
- 用户限制：`Easydict.xcodeproj/project.pbxproj` 仅修改 `Upload Debug Symbols to Sentry` 阶段（原有的 `DEVELOPMENT_TEAM` 本地改动已由用户撤回后再提交）。
- 非目标：修改 `2.28.0` 远程 GitHub Draft、执行正式发布或改动其他翻译业务代码。
- 验收标准：`plutil`、Shell/Python/JSON 检查、`asc workflow validate`、全部 `release-easydict` 单元测试、Xcode Build Phase 冒烟验证及 Debug 构建均通过。

## 工作计划

1. 将已批准的多方案推荐偏好写入 `~/.gemini/GEMINI.md`。
2. 按路线 2 恢复 `Easydict.xcodeproj` 自包含的 Sentry Build Phase（支持 `sentry.io,.sentry.io` 直连、环境变量覆盖、全凭据跳过与本地基准跳过开关），移除发布工作流中的 Sentry 阶段与 `upload-dsym.sh`。
3. 在 `release-common.sh`、`release-package.sh`、`release-preflight.sh`、`release-build.sh`、`release-auth.sh` 与 `prewarm-source-packages.py` 落实 R-04、R-05、G-01、G-02、G-03 修复。
4. 更新 `release-workflow.md`、`docs/releases/easydict.md` 与 `test_release_performance.py`。
5. 运行全部静态检查、单元测试、Xcode Build Phase 冒烟与 Debug 构建验证，复核 diff 后归档计划和记录。

## 风险与决策

- `Easydict.xcodeproj/project.pbxproj` 原有的 `DEVELOPMENT_TEAM` 改动已由用户撤回，仅保留无副作用的 `CLIEnvironment.swift` 规范排序与本任务 `Upload Debug Symbols to Sentry` 改动。
- Xcode Build Phase 中的 Sentry 上传对无 `sentry-cli` 或无任何常见 Sentry 凭据的情况直接记录跳过并退出 0，不再误报 failed；对实际上传失败保持非阻塞 warning。

## 进度

- [x] 写入 `~/.gemini/GEMINI.md` 全局规则。
- [x] 按路线 2 将 Sentry 回归 Xcode Build Phase 并清理发布脚本 Sentry 阶段。
- [x] 修复 R-04、R-05、G-01、G-02、G-03 并更新文档与测试。
- [x] 完成所有验证、复核差异并归档计划与变更历史。

## 验证

- `plutil -lint Easydict.xcodeproj/project.pbxproj`：通过（`OK`）。
- Xcode `Upload Debug Symbols to Sentry` Build Phase 冒烟测试：`sh -n` 通过；验证了 `Debug` 跳过、`EASYDICT_SKIP_SENTRY_UPLOAD=YES` 跳过、无凭据时跳过且退出 `0`、大小写 `NO_PROXY`/`no_proxy` 独立合并与 `*` 保留。
- `bash -n .agents/skills/release-easydict/scripts/*.sh`、`prewarm-source-packages.py` 与发布 Python 脚本 `compile()` 检查、`jq -es 'length == 1'`、以及 `asc workflow validate`：全部通过。
- `python3 -m unittest discover -s .agents/skills/release-easydict/tests -p 'test_*.py' -v`：87 项全部通过（含新增 6 项测试）。
- 修改文档的相对链接与锚点检查、`git diff --check`：通过。
- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：构建成功（55s，`112 hits / 112 cacheable tasks (100%)`）。

## 完成条件

- 所有既定修改与文档同步完成，全部验证命令通过，并完成本计划归档与 history 记录。
