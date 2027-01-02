# AGENTS.md

Easydict 是一款 macOS 词典和翻译应用，支持查词、文本翻译、划词翻译和 OCR 截图翻译。`AGENTS.md` 是 Agent 的唯一任务入口；专题规则只在对应文档维护。

## 外部贡献

协助外部贡献者前先阅读[贡献指南](CONTRIBUTING.md)。如果你不熟悉项目代码、缺少相关开发经验，或使用 AI Agent 时还不能独立审查和验证其改动，建议只提交详细的 Issue。只有理解并验证全部改动后才考虑提交 PR。

## 任务模式

### 计划模式

- 用户要求方案、分析、解释或评估时，只读取和检查现状并给出答复，不修改文件、Git 或外部服务。

### 执行模式

用户要求修改、修复、更新、实现或执行时，按以下顺序完成任务：

1. **执行前**：读取任务路由要求的专题规则；涉及重大架构/工程决策、复杂排障根因、跨模块大改动，或用户明确要求记录 history 时，读取 [`docs/histories/README.md`](docs/histories/README.md) 并按其规则执行。
2. **实现与验证**：完成范围内修改并按[构建与测试](docs/agents/build-and-test.md#测试与验证原则)验证；涉及用户可见界面或交互时，按[界面验证与截图](docs/agents/build-and-test.md#界面验证与截图)实测并截图。
3. **Review**：生产代码、复杂逻辑、跨模块或高风险变更验证通过后使用 [`review`](.agents/skills/review/SKILL.md) 审查（纯文档及简单低风险变更除外）；修复有效 finding 后重新验证和审查。
4. **交付**：满足记录条件时更新 history；必要验证和 Review 通过后创建本地提交（用户明确要求不提交或无差异时除外）。

### 通用规则

- 发现用户指令有明显错误或决策冲突时明确指出原因；无法确认修改授权时保持只读。
- 用户的禁止、范围和顺序要求优先。除下述维护授权外，`push`、创建 Pull Request、发布及其他外部写入仅在用户明确要求时执行。
- [维护收件箱处理 Issue](.agents/skills/maintainer-inbox/references/tasks-and-verification.md#issue-开发与交付)时，按该流程自动同步进展、推送任务分支并提交修复 PR，无需逐次确认。此授权不包含合并、发布或关单。
- 回复使用用户当前请求的语言；已有文档保持原语言；代码标识、API 名称、命令、路径、品牌名称和固定输出契约保留原文。
- 文档使用相对仓库路径，不提交机器本地绝对路径。
- 历史记录与设计文档仅在被当前任务明确采用时构成约束。

## Review guidelines

- 开发、`review`、`review-pr`、`submit-pr` 和自动维护共用[验证范围与交接](docs/agents/build-and-test.md#验证范围与交接)。本地开发提交前保留已验证快照，提交后、创建或更新 PR 前登记实测结果。接手时先核对已有证据，只补必要的缺项。
- 多个功能用独立工作树，构建和不共享状态的测试可并行。操作桌面、Debug 和共享偏好必须先取得[桌面队列](.agents/scripts/README.md#debug-实例管理agent-debug-apppy)的使用权。

- 提出、实现或审查新功能时，按[新功能的取舍](CONTRIBUTING.md#新功能的取舍)评估受益用户和对其他人的影响。新增常驻入口、设置项或改变默认行为时，检查必要性及更简洁的替代方案。
- 仅影响旁白（VoiceOver）的变化暂不列为缺陷。

## 手动 PR 协调

用户指定单个 PR 审查、修复、更新或处理线程时，按[手动单个 PR](.agents/skills/maintainer-inbox/references/tasks-and-verification.md#手动单个-pr)先登记，完成后更新进度并结束本次任务。只读查询、方案和普通讨论不占用任务。

## GitHub 评论身份

Easydict 自动回复统一通过 [maintainer-inbox](.agents/skills/maintainer-inbox/references/outreach.md) 使用 easydict-bot。发布通知和 submit-pr 关联回帖沿用项目入口。更新已有 PR 推送后、手动审查和定时复审时，按[审查线程处理](.agents/skills/maintainer-inbox/references/outreach.md#审查线程处理)检查全部开放线程。仅由 easydict-bot 回复并解决已确认修复或不再适用且无追问的线程。禁止通用个人账号写入，Bot 不可用时保留待办。其他授权边界和人工发言不变。

## 任务路由

- 官网与发布工作流：[官网维护](website/AGENTS.md)。仅官网变动按官网指南验证，客户端与官网混合变动分别验证。

- 构建、测试、工程文件与界面验证：[`build-and-test.md`](docs/agents/build-and-test.md)
- 代码质量、Swift、API 与本地化：[`coding-guidelines.md`](docs/agents/coding-guidelines.md)
- 重要任务 history 记录：[`histories/README.md`](docs/histories/README.md)
- 外部 Skills 与同步边界：[`skills.md`](docs/agents/skills.md)
- 产品与技术设计：[`design-docs/README.md`](docs/design-docs/README.md)
- 通用 UI 设计与交互规范（含设置界面与功能显隐）：[`ui-design.md`](docs/design-docs/ui-design.md)（改动用户界面或用户可见选项时默认采用）
- 修改或集成 maintainer-inbox 本身或其配套规则时，首次修改前从本地 `dev` 单独建临时分支和独立工作树。按[技能集成与清理流程](.agents/skills/maintainer-inbox/SKILL.md#修改技能后的自动部署)自动合入本地 `dev`、部署并删除临时分支。仅使用收件箱处理 Issue/PR 时不适用。
- GitHub Issue/PR 维护、单项状态变更与已授权的合并：[`maintainer-inbox`](.agents/skills/maintainer-inbox/SKILL.md)
- 基于社区反馈提交、创建或更新 PR、接手重写及合并时，配合 git-commit 和 submit-pr 执行[贡献署名](.agents/skills/maintainer-inbox/references/credits.md)。
- Git 分支命名：[`branch-naming.md`](.agents/skills/git-commit/references/branch-naming.md)
