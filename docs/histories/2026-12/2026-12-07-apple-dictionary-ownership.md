## 2026-12-07 | 任务：修复 Apple 词典列表的过度释放

**Links:** None

### 执行上下文

- **Agent Name:** `Claude Code`
- **Model:** `claude-opus-5-5`
- **Environment:** `macOS 15.7.7 / Xcode 26.1.1 (17B100)`

### 用户请求

打开查询窗口约 15 秒后应用崩溃，之后快捷键无法再打开窗口。崩溃发生在主线程：DictionaryServices 的
`delayedWriteDictionariesCache` 写入词典缓存时，`CFPropertyListWrite` 访问了已释放的对象；崩溃前日志刚输出
`+[TTTDictionary activeDictionaries]` 列出的 10 本启用词典。

### 变更

- `TTTDictionary` 读取 `DCSGetActiveDictionaries`、`DCSDictionaryGetName`、`DCSDictionaryGetShortName`、
  `DCSDictionaryGetIdentifier` 和 `DCSDictionaryGetURL` 的返回值时改用 `__bridge`。这些函数按 Get 规则返回
  DictionaryServices 持有的对象，此前的 `__bridge_transfer` 让 ARC 多释放一次。启用词典数组被释放后，
  DictionaryServices 写入缓存时访问该数组，应用崩溃。属性为 `copy` 或 `strong`，赋值时自行持有。
- 删除“`DCSGetActiveDictionaries()` 只能调用一次，否则崩溃”的注释，改为说明所有权；该注释描述的是同一次过度释放的另一种表现。
- 名称、短名称、标识符和 URL 赋给 `copy` 或 `strong` 属性，`__bridge_transfer` 的多余释放与属性的持有相抵，
  只要包装对象存在就不会暴露；`availableDictionaries` 按名称去重时立即释放的包装对象会多释放这些值。这部分修正
  依据 Get 规则和引用计数的测量，没有对应测试。
- `AppleDictionaryTests` 新增测试：构建 `TTTDictionary.activeDictionaries()` 后再次读取系统的启用词典列表。

### 设计意图

只修正所有权，不改变缓存方式：`dispatch_once` 缓存的列表仍只构建一次。DictionaryServices 每次返回同一个数组，
保留缓存不影响结果。

### 验证

- 独立程序（macOS 15.7.7）：`DCSGetActiveDictionaries()` 三次调用返回同一地址，引用计数为 1；按
  `__bridge_transfer` 释放一次后，下一次调用崩溃（退出码 133）。`DCSDictionaryGetName()` 返回的名称引用计数为 2；
  每次释放时第二轮读取崩溃（退出码 139）。不释放时三轮读取均正常。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/AppleDictionaryTests`：新测试通过。仅将
  `DCSGetActiveDictionaries` 一行恢复为 `__bridge_transfer` 后，测试宿主在该测试中崩溃（Signal 11）。同一 suite 的 `Embeds local dictionary audio`
  在未修改的 upstream `dev` 上同样失败（`absolute: true`，8 个问题），与本次改动无关。
- 未验证：DictionaryServices 实际写入缓存的时机（崩溃不是每次打开窗口都发生）。

### 受影响文件

- `Easydict/objc/Libraries/DictionaryKit/TTTDictionary.m`
- `EasydictTests/Service/AppleDictionaryTests.swift`
- `docs/histories/2026-12/2026-12-07-apple-dictionary-ownership.md`

### 后续事项

- None
