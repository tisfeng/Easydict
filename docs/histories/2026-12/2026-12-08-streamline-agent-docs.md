## 2026-12-08 | 任务：精简并优化 Agent 核心规则文档

<!-- 文件名：YYYY-MM-DD-<slug>.md（规则见 docs/histories/README.md#命名与-slug）。 -->

**Links:** [completed plan](../../../docs/exec-plans/completed/2026-12/2026-12-08-streamline-agent-docs.md)

### 执行上下文

<!-- 如实填写当前运行上下文提供的名称、模型与环境（macOS / Xcode 版本）；无法取得时填 Unknown，不得猜测或编造。 -->

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

全面检查 Easydict 中由早期 GPT 起草的 Agent 相关文档（`AGENTS.md`、`docs/agents/`、`docs/exec-plans/`、`docs/histories/`、`docs/references/`、`docs/design-docs/application-architecture.md`、`.agents/scripts/README.md`），消除过多防御规则、描述不清与重复啰嗦问题并按批准方案落地改进。

### 变更

- 精简 `AGENTS.md`：移除与 `build-and-test.md` 重复的 `xcodebuild` 门禁及 PR 界面复述、移除空壳 `docs/references/README.md` 路由与通用元规则。
- 重构 `docs/agents/build-and-test.md`：拆分源码/工程变更与纯文档/构建图外脚本的交付门禁（后者免除 `xcodebuild`）；外链 `.agents/scripts/README.md` 不再复述 preflight 检查明细；拆分翻译服务验证 230 字长句；凝练界面证据交付要求；放宽测试规则以允许核心行为测试同时保留生产 hook/重型 mock 确认与禁止凑数测试红线。
- 精简 `docs/agents/coding-guidelines.md` 与 `docs/design-docs/application-architecture.md`：压平过度防御条款及冗长的 `static`/常量说明，移除跨文档重复，保留全部技术与边界规则。
- 精简 `docs/agents/skills.md`：移除设计长文与过时旧版本说明（`v0.6.3`、`v0.8.0`、`Python 3.12`），对齐当前 `tisfeng/skills` `v0.13.0` 基线与操作红线。
- 精简 `docs/exec-plans/` 与 `docs/histories/` 的 `README.md` 及模板：保留 `Agent Name`、`Model`、`Environment` 字段并将 11 行重复法律腔 HTML 注释收口为 1 行。
- 精简 `.agents/scripts/README.md` 为清晰命令与环境变量速查表，并删除空壳 `docs/references/README.md`（11 个原目标文档合计由 533 行 / 33,979 字节精简至 346 行 / 22,670 字节）。

### 设计意图

只删除跨文件重复、防御性套话和已过时细节，完整保留行为红线、调试安全隔离（绝不触碰 `com.izual.Easydict`）与跨文档引用锚点；将交付门禁按实际风险分层，避免纯文档任务被无关的全量 Xcode 构建阻塞。

### 验证

- `.agents/scripts/agent-preflight.py --base dev`：通过（`whitespace_conflicts`、`markdown_links`、`swiftlint` 均 PASS）。
- 全量活跃 Markdown（82 个非归档 `.md` 文件）链接/锚点校验及本地绝对路径检查：通过（0 断链、无本地绝对路径）。
- `xcodebuild`：未执行（本次仅改动 Markdown 文档，按更新后的门禁规则免除）。

### 受影响文件

- `AGENTS.md`
- `docs/agents/build-and-test.md`
- `docs/agents/coding-guidelines.md`
- `docs/agents/skills.md`
- `docs/exec-plans/README.md`
- `docs/exec-plans/templates.md`
- `docs/histories/README.md`
- `docs/histories/template.md`
- `docs/references/README.md`（已删除）
- `docs/design-docs/application-architecture.md`
- `.agents/scripts/README.md`
- `docs/exec-plans/completed/2026-12/2026-12-08-streamline-agent-docs.md`
- `docs/histories/2026-12/2026-12-08-streamline-agent-docs.md`

### 后续事项

- `None`
