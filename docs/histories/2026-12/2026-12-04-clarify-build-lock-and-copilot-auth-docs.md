## 2026-12-04 | 任务：明确构建锁行为与 Copilot 认证说明

**Links:** commit `4da2992a6`

### 执行上下文

- **Agent Name:** `Antigravity`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

落实对提交 `4da2992a6` 交叉审查达成一致的两项文档 P3 修复及一项既有构建 README 措辞收窄，不修改代码与工程文件。

### 变更

- 更新 [构建脚本 README](../../../.agents/scripts/README.md)：将 `.easydict-build.lock` 锁冲突退出码 `1` 限定为构建和测试动作，补充手动 `prune` 会跳过持锁目录并继续扫描；将 `EASYDICT_AGENT_DISABLE_PRUNE` 的默认保留描述收窄为每次清理尝试保留一份匹配当前依赖的校验通过种子。
- 同步更新 [英文用户指南](../../user-docs/en/GUIDE.md) 与 [中文用户指南](../../user-docs/zh/GUIDE.md) 的 GitHub Copilot 章节：将 `copilot login` 明确为默认方式、导出受支持的 GitHub token 环境变量为替代方式，并注明一次性配置目录仅包含账号标识、不会带入原 `config.json` 中的明文凭据。

### 设计意图

只修正文档与实际脚本、代码实现之间的边界偏差，不将上游 CLI 的凭据优先级承诺为 Easydict 自身契约，也不为既有跨目录并发清理竞态引入额外根锁复杂度。

### 验证

- `git diff --check`：通过，无空白错误。
- 相对 Markdown 链接检查：`.agents/scripts/README.md`、`docs/user-docs/en/GUIDE.md`、`docs/user-docs/zh/GUIDE.md` 及本记录的相对链接均有效。
- `git status --short` 与 `git diff --stat`：仅包含上述 3 份文档修改与本 history 新增，未触及源码或工程文件。

### 受影响文件

- `.agents/scripts/README.md`
- `docs/user-docs/en/GUIDE.md`
- `docs/user-docs/zh/GUIDE.md`
- `docs/histories/2026-12/2026-12-04-clarify-build-lock-and-copilot-auth-docs.md`

### 后续事项

- `None`
