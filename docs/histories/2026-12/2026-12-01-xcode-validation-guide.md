## 2026-12-01 | 任务：简化构建指南并迁移 Xcode 脚本

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-01-xcode-validation-guide.md)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

按先代码、后界面的顺序简化构建与测试指南，将构建脚本收拢到 `scripts/xcode/` 并实测新入口。

### 变更

- 主指南用一张表说明各类改动的验证顺序。千帆示例给出真实服务函数、测试计划、用例筛选方式及对应的查询窗口验收场景。
- 将 Debug 构建入口、依赖预热脚本及脚本说明归入同一目录。入口从自身位置定位仓库与同级 helper。

### 设计意图

日常开发先查主指南，配置缓存或排障时再读脚本说明。迁移沿用现有工作树标识和预热机制，既有文档的界面验收链接仍指向主指南。

### 验证

- 普通 Debug `build` 成功。预热脚本与迁移前的 Git blob 相同，Shell 语法和 Python 编译检查通过。
- 从仓库外的空构建目录启动预热，匹配 66 个锁定修订，13 个远端产物均位于克隆内。
- `build-for-testing` 成功；在同一 DerivedData 下用 `test-without-building` 运行 `UtilityFunctionsTests`，结果包记录 13 项通过，0 项失败或跳过。测试二进制的 inode、大小和修改时间均未改变。
- 向新入口和原生 xcodebuild 传入同一个无效参数，均返回 64；核对默认 DerivedData 的工作树标识与原算法一致。
- 对文档中的千帆命令执行 Xcode 测试枚举，`LocalEnvironment` 唯一选中的用例为 `QianfanServiceTests/validatesQianfanTranslation()`。本次验证命令选择，不调用外部翻译服务或启动查询 UI。
- 主指南从 114 行缩至 50 行。已验证新链接、现有入站锚点及现行调用路径，`git diff --check` 通过。

### 受影响文件

- `docs/agents/build-and-test.md`
- `scripts/xcode/{README.md,agent-xcodebuild.sh,prewarm-source-packages.py}`
- 本记录及关联执行计划

### 后续事项

- None
