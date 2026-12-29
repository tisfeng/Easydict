## 2026-12-07 | 任务：DictionaryServices 借用对象被提前释放

- **Links:** [PR #1443](https://github.com/tisfeng/Easydict/pull/1443)、
  [12-07 所有权复现](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-07-apple-dictionary-ownership.md)
- **Context:** `Claude Code / claude-opus-5-5 / macOS 15.7.7 / Xcode 26.1.1 (17B100)`

### 目标

查询窗口打开约 15 秒后，系统在 delayedWriteDictionariesCache 写入缓存时崩溃。发生位置晚于词典读取。

### 关键决策与变更

- DCSGetActiveDictionaries 和词典名称、标识、URL 等 Get 接口返回借用对象。原 Objective-C 桥接转移了所有权，导致 ARC 额外释放。
- 改为不转移所有权的桥接，保留当时列表的单次快照语义。排查延迟崩溃时应追溯对象来源，不能只检查崩溃栈顶的序列化代码。

### 验证

macOS 15.7.7 独立程序连续三次取得相同数组地址。额外释放一次后下次调用崩溃，名称对象重复释放也会崩溃。不释放时三轮正常。
审查复验 6 项通过。原作者仅恢复数组的一处所有权转移，测试宿主收到 Signal 11。系统实际写缓存的时机仍不确定。
