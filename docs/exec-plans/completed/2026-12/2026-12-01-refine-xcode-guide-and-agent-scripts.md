# 调整 Agent Xcode 脚本位置并补全验证指南

- 状态：completed
- 创建日期：2026-12-01
- 负责人：isfeng
- 关联 Issue/PR：none

## 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

提交 `e00bef84b` 将 Xcode 构建脚本归入 `scripts/xcode/` 并精简了 `docs/agents/build-and-test.md`。审查与用户确认后发现：
1. Agent 专用构建脚本更适合放在 `.agents/scripts/`，避免与产品或通用脚本目录混淆；
2. 需要由 `agent-xcodebuild.sh` 直接拦截命令行或环境变量中的 `ENABLE_PREVIEWS`，替代仅靠文档约束；
3. `docs/agents/build-and-test.md` 精简时遗漏或弱化了服务测试防伪造红线、UI 验收前无需询问直接替换 `com.izual.Easydict-debug` 旧实例的边界、非 Debug 配置提醒、无覆盖测试时的编译保底以及集中式测试资源目录约定。

## 目标与范围

- 目标结果：将 `scripts/xcode/` 迁入 `.agents/scripts/`，在脚本内强制拦截 `ENABLE_PREVIEWS`，并在 `docs/agents/build-and-test.md` 补齐遗漏与漂移条款。
- 允许修改路径：`scripts/xcode/*`（迁出删除）、`.agents/scripts/*`、`docs/agents/build-and-test.md`、本计划（完成后归档至 `docs/exec-plans/completed/2026-12/2026-12-01-refine-xcode-guide-and-agent-scripts.md`）及同任务 history `docs/histories/2026-12/2026-12-01-refine-xcode-guide-and-agent-scripts.md`。
- 同任务 history：`docs/histories/2026-12/2026-12-01-refine-xcode-guide-and-agent-scripts.md`
- 用户限制：按审查讨论确定的三项方案执行；不修改历史提交 `e00bef84b` 及其已有计划/历史记录；不 push。
- 非目标：不修改产品代码、`.agents/skills/`、`skills-lock.json` 或 Xcode 工程配置。
- 验收标准：静态检查、仓库外命令行拦截与真实 Debug 构建、全库链接与锚点核对全部通过。

## 工作计划

1. 将 `scripts/xcode/` 下三个文件迁至 `.agents/scripts/`，在 `agent-xcodebuild.sh` 中拦截环境变量和参数里的 `ENABLE_PREVIEWS`，更新 `.agents/scripts/README.md`。
2. 按确认方案补齐并修正 `docs/agents/build-and-test.md` 的验证表、服务测试红线、Debug 实例替换与截图要求、测试与资源目录约定。
3. 从仓库外执行语法检查、参数拦截测试、真实 Debug 构建以及全库引用和链接检查。
4. 自查完整 diff，归档计划并填写 history，创建本地提交。

## 风险与决策

- `.agents/scripts/` 与原 `scripts/xcode/` 目录深度相同（均距仓库根两级），`cd "$script_dir/../.."` 仍指向工作树根目录，不改变 DerivedData checkout hash，可沿用现有工作树缓存。
- 当前 worktree 不含 `Easydict-debug.local.xcconfig`，验证构建时传入 `CODE_SIGNING_ALLOWED=NO`。
- 将 Xcode IDE Test Plan 切换提示从 `.agents/scripts/README.md` 移入 `docs/agents/build-and-test.md` 的翻译服务验证示例，避免跨文档重复并贴合上下文。

## 进度

- [x] 迁移 `scripts/xcode/` 至 `.agents/scripts/` 并更新脚本与说明
- [x] 补全并修正 `docs/agents/build-and-test.md`
- [x] 运行语法、参数拦截、仓库外构建与链接检查
- [x] 自查 diff、归档计划、写入 history 并本地提交

## 验证

- 静态与语法检查：`bash -n .agents/scripts/agent-xcodebuild.sh`、`/usr/bin/python3 -m py_compile .agents/scripts/prewarm-source-packages.py`、`git diff --check` 全部通过。
- 仓库外命令行与拦截测试：从 `/tmp` 调用 `.agents/scripts/agent-xcodebuild.sh --help` 返回 `0`；传入命令行 `ENABLE_PREVIEWS=YES` 与环境变量 `ENABLE_PREVIEWS=YES` 均被拦截并返回 `2`。
- 仓库外真实构建：从 `/tmp` 运行 `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO` 成功（`exit 0`，耗时 144s / 总计 172s，成功预热 `SourcePackages`，CAS 命中 3234 / 3263）。
- 全库引用与链接检查：现行文档和脚本无 `scripts/xcode` 残留；所有指向 `docs/agents/build-and-test.md` 的 14 处入站链接及锚点、`README.md` 出站链接以及计划与历史互链全部有效。详细记录见[历史记录](../../../histories/2026-12/2026-12-01-refine-xcode-guide-and-agent-scripts.md)。

## 完成条件

- `.agents/scripts/` 包含迁移后的脚本与说明且原 `scripts/xcode/` 已清理。
- `agent-xcodebuild.sh` 正确拦截环境变量与命令行参数中的 `ENABLE_PREVIEWS`，并成功完成仓库外 Debug 构建。
- `docs/agents/build-and-test.md` 与 `.agents/scripts/README.md` 的链接、锚点和规则一致性验证通过，history 与本地提交完成。
