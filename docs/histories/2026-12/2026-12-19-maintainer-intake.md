## 2026-12-19 | 任务：全天维护与 Issue 分诊

- **Links:** [Issue 1446](https://github.com/tisfeng/Easydict/issues/1446)、[Issue 1473](https://github.com/tisfeng/Easydict/issues/1473)
- **Context:** Codex / macOS

### 目标

区分后台巡查与前台实测，让开放 Issue 有可追踪的状态，不把普通调查交给维护者。

### 关键决策与变更

- 全天接收事件，界面验证按上海时间延后，保留待验证场景并阻止提前邀审。
- 维护者用 no bot 控制逐帖保护。库存首次登记只补缺失值，具体进展需回执。新决定绑定版本及证据。
- 监听器副本、时间配置与两项本机任务独立部署，不能只更新仓库。

### 验证

维护流程测试覆盖时间边界、人工保护、标签替换和延期门禁。手动核对开放 Issue 与 GitHub 回执，静默期不启动应用。
