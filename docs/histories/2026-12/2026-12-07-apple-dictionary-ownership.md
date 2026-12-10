## 2026-12-07 | 任务：修复 Apple 词典列表的过度释放

**Links:** https://github.com/tisfeng/Easydict/pull/1443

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
  DictionaryServices 持有的对象，此前的 `__bridge_transfer` 让 ARC 多释放一次（与后续延迟写缓存阶段出现的
  已释放对象崩溃一致）。属性为 `copy` 或 `strong`，赋值时自行持有。
- 删除“`DCSGetActiveDictionaries()` 只能调用一次，否则崩溃”的注释，改为说明所有权；该注释描述的是同一次过度释放的另一种表现。
- 名称、短名称、标识符和 URL 赋给 `copy` 或 `strong` 属性：在不可变对象 `copy` 等价于 `retain` 且包装对象常驻时，
  `__bridge_transfer` 的多余释放常在包装对象存活期间被掩盖；一旦发生副本创建或 `availableDictionaries` 按名称去重
  销毁重复包装对象，就会暴露多余释放。这部分修正依据 Get 规则和引用计数测量，没有对应测试。
- `AppleDictionaryTests` 新增测试：构建 `TTTDictionary.activeDictionaries()` 后再次读取系统的启用词典列表。

### 设计意图

只修正所有权，不改变缓存方式：`dispatch_once` 缓存的列表仍只构建一次，保持既有单次快照语义，避免扩大改动范围（在实测条件下 `DCSGetActiveDictionaries()` 返回同一缓存数组指针，但框架内部仍可通过 `DCSSetActiveDictionaries` 替换列表）。

### 验证

- 独立程序（原报告 macOS 15.7.7）：`DCSGetActiveDictionaries()` 三次调用返回同一地址，引用计数为 1；按
  `__bridge_transfer` 释放一次后，下一次调用崩溃（退出码 133）。`DCSDictionaryGetName()` 返回的名称引用计数为 2；
  每次释放时第二轮读取崩溃（退出码 139）。不释放时三轮读取均正常。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/AppleDictionaryTests CODE_SIGNING_ALLOWED=NO`（基线 `dev` `659ba4711`）：
  - 审查复验（Xcode 27.2.0）：`Project warnings: 0`，6 项测试全通过（含 `Leaves the active dictionary list to DictionaryServices`）。
  - 原作者复验（macOS 15.7.7 / Xcode 26.1.1）：新测试通过；仅将 `DCSGetActiveDictionaries` 一行恢复为 `__bridge_transfer` 后，测试宿主在该测试中崩溃（Signal 11）；同一 suite 的 `Embeds local dictionary audio`（`absolute: true`）在作者环境未修改的 `dev` 上同样失败（8 个问题），与本次改动无关。
- `.agents/scripts/agent-preflight.py --base 659ba4711`：`whitespace_conflicts`、`markdown_links`、`test_policy`、`swiftlint` 全部通过。
- 未验证：DictionaryServices 实际写入缓存的时机（崩溃不是每次打开窗口都发生）。

### 受影响文件

- `Easydict/objc/Libraries/DictionaryKit/TTTDictionary.m`
- `EasydictTests/Service/AppleDictionaryTests.swift`
- `docs/histories/2026-12/2026-12-07-apple-dictionary-ownership.md`

### 后续事项

- None
