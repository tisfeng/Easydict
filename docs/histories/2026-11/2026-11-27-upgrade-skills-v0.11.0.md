## 2026-11-27 | 任务：升级受管 Skills 至 v0.11.0

**Links:** [Skills v0.11.0](https://github.com/tisfeng/skills/releases/tag/v0.11.0)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

在上游发布后升级本项目锁定的 `tisfeng/skills`。

### 变更

- 同步六项技能的目录与 lock，移除已退役的宿主元数据和简化指南文件。
- 更新现行安装说明的版本与来源依据。

### 设计意图

以固定 tag 的安装结果更新受管快照，保留项目本地技能和独立来源。

### 验证

- 六项技能的 50 个文件与固定 tag 隔离安装一致，独立重算的 SHA-256 与 lock 一致。
- `git diff --check`、lock JSON、技能入口和相对引用检查通过。

### 受影响文件

- `.agents/skills/` 下的受管技能
- `skills-lock.json`
- `docs/agents/skills.md`

### 后续事项

- None
