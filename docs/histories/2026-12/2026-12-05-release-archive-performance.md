## 2026-12-06 | 任务：加速 Easydict 发布归档与公证

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-05-release-archive-performance.md) · [Sparkle 签名文档](https://sparkle-project.org/documentation/)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

修复发布前依赖冷下载、公证及 Sentry 上传顺序、Sparkle 签名弹窗。实测 Release CAS 收益，现有 2.28.0 保持 Draft。

### 变更

- Release 在初次 Archive 与 clean 回退前均使用已有的依赖预热。只复用匹配锁定修订的 Agent、IDE 或 Release 缓存。
- Release 默认启用独立 CAS，限制为 16G，可用 `EASYDICT_RELEASE_ENABLE_CAS=0` 关闭。真实源码路径供 dSYM 源码上下文使用。
- Apple 公证的 S3 上传默认直连，上传超时为 15 分钟。Sentry 符号上传放在本地或 GitHub 资产验证之后，失败可按版本独立补传。
- 导出既有 Sparkle Ed25519 密钥到仓库外受限目录，发布入口校验文件权限，并以文件方式签名。

### 设计意图

优先完成安装包与公证上传，符号上传复用同一归档的 dSYM。归档工作树仍对应该版本提交时一并上传源码上下文。编译优化通过独立缓存与 Release 对照验证。

### 验证

- 三轮使用同一冻结源码 `4173f8ab1`、build 71、同一 DerivedData 路径、预热依赖、双架构和 Developer ID 签名。每轮从干净编译产物开始。
- 关闭 CAS 的 Archive 为 `565.09s`。空 CAS 为 `424.57s`，命中 `0/3597`。热 CAS 为 `109.12s`，命中 `3597/3597`。热 CAS 比关闭少 `455.97s`（80.69%），比同配置的空 CAS 少 `315.45s`（74.30%）。每种条件运行一次，空 CAS 与关闭 CAS 的差异未归因于命中。
- 隔离 App 公证第一次直连提交被 Apple 接受，签名、票据与 Gatekeeper 验证共 `226.76s`。DMG 共用上传逻辑，本轮使用现有草稿的原 DMG。
- 文件模式签名重现原 ZIP 的 Ed25519 签名，系统日志未记录 `generate_appcast` 授权提示。Sentry 的 Xcode 延后、工作流顺序及独立补传入口通过本地验证。
- 发布工具 81 项测试与 Xcode 工程、Shell、Python、workflow 和 Skill 检查通过。2.28.0 仍处于 GitHub Draft 阶段。

### 受影响文件

- `.agents/scripts/prewarm-source-packages.py`
- `.agents/skills/release-easydict/`
- `Easydict.xcodeproj/project.pbxproj`
- `docs/releases/easydict.md`
- `docs/exec-plans/completed/2026-12/2026-12-05-release-archive-performance.md`

### 后续事项

- 2.28.0 待审阅。基准与本地验证日志保留于 `.tmp/release/archive-cas-study/`。
