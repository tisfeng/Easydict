## 2026-12-06 | 任务：新增“Enter 换行、Shift + Enter 查询”设置

**Links:** None

### 执行上下文

- **Agent Name:** `Claude Code`
- **Model:** `claude-sonnet-5-5`
- **Environment:** `macOS 15.7.7 / Xcode 26.1.1 (17B100)`

### 用户请求

查询输入框中 Enter 直接发起查询，无法用 Enter 换行。希望像 DeepL 一样用 Enter 换行、Shift + Enter 查询，
作为可选设置，默认保持现有行为。

### 变更

- 通用设置的“输入框”分组新增开关，默认关闭。开启后输入框中 Enter 插入换行，Shift + Enter 发起查询（同样先取消
  待发出的自动查询）。
- `EZQueryView` 的 `insertNewline:` 分支读取该设置决定 Enter 与 Shift + Enter 的作用。
- 输入框占位提示随开关切换，开启时使用新文案 `query.input.placeholder.enter_inserts_newline`。占位文本由
  `EZBaseQueryViewController` 的 `queryViewPlaceholderText` 生成，创建输入框时应用；开关变化时
  `MyConfiguration` 发出 `didChangeEnterInsertsNewline` 通知，已打开的窗口随即更新提示。设置占位文本后输入框
  及其子视图标记为需要重绘，空输入框立即显示新提示：TextKit 2 下提示由文本视图的子视图绘制，只重绘文本视图本身
  时屏幕上保留旧提示。
- 两个新文案补齐 7 种语言。用户指南中 `Return` / `Shift + Return` 一行补充开关说明（英文、中文）。

### 设计意图

默认行为不变，所以不影响已有用户，也与上游行为一致。开关变化的通知沿用字号设置的做法：`Defaults` 发布者
转为通知，查询窗口的控制器订阅后更新输入框提示，固定和主窗口在打开时修改设置也能立即反映。

### 验证

- `git diff --check`：通过。`Easydict/App/Localizable.xcstrings`：`jq -es 'length == 1'` 返回 `true`。
- 构建与测试在 macOS 15.7.7 / Xcode 26.1.1 上进行，附加参数与既有记录相同（`EASYDICT_AGENT_DISABLE_CAS=1`、
  `CODE_SIGN_ENTITLEMENTS`、`EXCLUDED_SOURCE_FILE_NAMES`、`ASSETCATALOG_COMPILER_APPICON_NAME=white-black-icon`）。
- `.agents/scripts/agent-xcodebuild.sh build`：通过，改动文件无新增警告。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/LocalizationTests`：5 个测试通过。
- 使用本次构建的 `Easydict-debug.app` 在固定窗口（单栏，Bing）实测。测试机会话锁定，按键通过调用
  `doCommandBySelector:` 和用 `[NSApp postEvent:atStart:]` 投递的键盘事件（键码 36，Shift 标志）完成：
  - 开关关闭：Enter 发起查询（日志 `query: English --> Russian`，查询计数 0→1），文本中没有换行；Shift + Enter
    插入换行，不发起查询。
  - 开关开启：Enter 插入换行，不发起查询；Shift + Enter 发起查询（查询计数 1→2）。
  - 占位提示：窗口保持打开、输入框为空时，通过进程内写入、外部 `defaults write` 和设置页开关切换，截图中的提示
    每次都随之变化，与对应提示的参考截图一致。改动前只重绘文本视图本身，屏幕上保留旧提示，直到输入并删除一个
    字符。强制使用 TextKit 1 时提示同样随之变化。输入框非空时文本、光标和撤销不受影响；开启“输入时自动查询”
    时切换不发起查询。
  - 设置页“输入框”分组的第四个开关即新开关，点击后偏好在 0 和 1 之间切换。
- 未验证：物理键盘、输入法组字过程中的 Enter、深色主题和迷你窗口中的占位提示。

### 受影响文件

- `Easydict/Swift/Feature/Configuration/Defaults.Keys+Extension.swift`
- `Easydict/Swift/Feature/Configuration/MyConfiguration.swift`
- `Easydict/Swift/View/SettingView/Tabs/TabView/GeneralTab.swift`
- `Easydict/objc/ViewController/View/QueryView/EZQueryView.m`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `Easydict/App/Localizable.xcstrings`
- `Easydict/Swift/Utility/Extensions/Notification/Notification+Name.swift`
- `docs/user-docs/en/GUIDE.md`
- `docs/user-docs/zh/GUIDE.md`
- `docs/histories/2026-12/2026-12-06-enter-inserts-newline.md`

### 后续事项

- None
