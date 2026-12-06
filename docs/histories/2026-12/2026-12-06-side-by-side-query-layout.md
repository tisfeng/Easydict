## 2026-12-06 | 任务：新增查询窗口左右并排布局

**Links:** [执行计划](../../exec-plans/completed/2026-12/2026-12-06-side-by-side-query-layout.md)、[定位设计](../../design-docs/query-window-placement.md)

### 执行上下文

- **Agent Name:** `Claude Code`
- **Model:** `claude-opus-5-5`
- **Environment:** `macOS 15.7.7 / Xcode 26.1.1 (17B100)`

### 用户请求

查询窗口把原文和译文上下排列，长文本难以对照。希望像 DeepL 桌面版一样左右并排显示原文和译文，
作为可选的窗口配置，默认关闭。窗口位置和快捷键不在本次范围内。

### 变更

- 窗口配置新增按窗口类型保存的“左右并排布局”开关，默认关闭，新增 7 种语言的文案。开关开启时，
  “显示输入框”和“显示语言选择栏”两个开关不可用。
- 开启后表格只保留结果行；语言选择栏占满顶部，输入框在左栏，结果在右栏，两栏等宽。切换即时生效。
- 并排布局下窗口不随内容改变高度，只保证两栏最小尺寸，较小的窗口从左上角放大一次。输入框去掉按文本计算的
  最小高度约束，随栏高变化并自行滚动。传统滚动条占用的宽度计入左栏，浮动滚动条不占宽度，两栏保持等宽；
  系统滚动条样式改变时重新布局两栏并重新计算结果高度。
- 切换界面语言时重建并排布局的输入框和语言选择栏，与单栏布局重新加载表格行的效果一致。
- 结果单元格按布局使用各自的复用标识。复用的单元格按上次的宽度计算结果高度，切换布局后另一种布局留下的
  单元格会让结果行过高或被截断。
- 创建查询窗口时恢复保存的窗口框架。此前保存的框架被当作内容区域，窗口每次启动增高一个标题栏的高度，所有窗口类型
  都受影响，并排布局不再按内容调整高度后才显现。新增回归测试 `QueryWindowFrameTests`。
- 窗口配置变化后，输入框行按已有文本恢复高度。此前该行回到最小高度，直到文本变化；新建的输入框在表格添加该行时
  就报告文本高度，行视图随后又按同样的增量拉高它，底部按钮被截断。现在行高确定后，尺寸不符的输入框重新加入该行。
  打开“显示输入框”和从并排布局切回单栏都经过这一路径。
- 语言选择栏宽度变化时重新计算按钮间距，按钮保持在左右两半的中间，单栏布局改变窗口宽度后同样生效。
- 在查询窗口定位设计中补充并排布局的尺寸规则。

### 设计意图

单栏布局按内容决定窗口高度，并排布局交给用户决定窗口尺寸，两栏各自滚动，流式结果返回时窗口保持不动。
输入框和语言选择栏在并排时不经过表格，表格的行映射只需关闭两个行开关。共享的最小窗口尺寸保持不变，
结果视图依赖它计算按钮宽度。

### 验证

- `git diff --check`：通过。
- 构建与测试在 macOS 15.7.7 / Xcode 26.1.1 上进行。该版本无法编译 `.icon` 资源和 `Test.cancel`，构建时附加
  `EASYDICT_AGENT_DISABLE_CAS=1`、`CODE_SIGN_ENTITLEMENTS=Easydict/App/Easydict.entitlements`（绝对路径）、
  `EXCLUDED_SOURCE_FILE_NAMES=Easydict-26.icon Easydict-27.icon`（测试另加 `CombinedOCRTranslationTests.swift
  CodexFormulaImageTests.swift`）和 `ASSETCATALOG_COMPILER_APPICON_NAME=white-black-icon`。
- `.agents/scripts/agent-xcodebuild.sh build`：通过，改动文件无新增警告。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/QueryWindowFrameTests
  -only-testing:EasydictTests/ReverseTranslationTests -only-testing:EasydictTests/LocalizationTests`：3 个 suite
  共 14 个测试通过。去掉恢复窗口框架的一行后，`QueryWindowFrameTests` 的两种窗口类型均失败，窗口高度为 428 pt，
  保存的框架为 400 pt。
- `Easydict/App/Localizable.xcstrings`：`jq -es 'length == 1'` 返回 `true`。
- 使用本次构建的 `Easydict-debug.app` 在固定窗口实测（Claude 翻译一段约 2200 字符的俄语文本）：
  - 开关关闭：单栏布局与改动前一致，日志中没有约束冲突。
  - 开关开启：语言选择栏在顶部，两栏等宽；403 pt 宽的窗口从左上角放大到最小宽度 730 pt。
  - 流式返回：1 s 至 10 s 的 6 次采样中窗口保持 800×420，结果在右栏内增长。
  - 两栏内容都超出栏高时各自显示滚动条。
  - 窗口框架 `{{300, 200}, {900, 600}}` 连续重启 3 次保持不变；改动前的构建每次启动增高 28 pt。
  - 开关切换通过在进程内发送 `didChangeWindowConfiguration` 通知完成：403×574 开启后为 730×574，关闭后保持
    730×574，表格回到顶部。
  - 两种布局下界面语言在 English 与简体中文之间切换，语言选择栏和输入框文案随之更新，结果行高度正确。
  - 滚动条宽度：常显样式下左栏与结果单元格均为 344.5 pt；`AppleShowScrollBars` 设为 `WhenScrolling` 后，
    重启和运行中切换（发送 `AppleShowScrollBarsSettingChanged`）两种情况下均为 350 pt；切回常显样式后恢复为
    344.5 pt，结果高度随宽度重新计算。
  - 输入框行：并排布局下重启并查询后关闭开关，以及单栏隐藏输入框、查询后再打开“显示输入框”，输入框均为
    699×338 pt，与行高一致，底部按钮可见；之后再发送一次配置通知，行高保持 338 pt。改动前的构建在后一场景中
    输入框为 699×579 pt。
  - 设置页：并排布局开启时“显示输入框”和“显示语言选择栏”显示为不可用，关闭后恢复可用。开关状态通过写入偏好切换。
- 未验证：在栏内用滚轮滚动、在设置页点击开关、macOS 27 / Xcode 27。

### 受影响文件

- `Easydict/Swift/Feature/Configuration/WindowConfigurationKey.swift`
- `Easydict/Swift/Feature/Configuration/Configuration+Extension.swift`
- `Easydict/Swift/View/SettingView/Tabs/View/WindowConfigurationView.swift`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryViewController.m`
- `Easydict/objc/ViewController/Window/BaseQueryWindow/EZBaseQueryWindow.m`
- `Easydict/objc/ViewController/Cell/EZSelectLanguageCell.m`
- `Easydict/objc/ViewController/View/QueryView/EZQueryView.h`
- `Easydict/objc/ViewController/View/QueryView/EZQueryView.m`
- `Easydict/App/Localizable.xcstrings`
- `EasydictTests/Feature/Query/QueryWindowFrameTests.swift`
- `Easydict.xcodeproj/project.pbxproj`
- `docs/design-docs/query-window-placement.md`
- `docs/exec-plans/completed/2026-12/2026-12-06-side-by-side-query-layout.md`
- `docs/histories/2026-12/2026-12-06-side-by-side-query-layout.md`

### 后续事项

- 运行中从浮动滚动条切回常显滚动条时，右栏的滚动位置下移，移动量等于结果变高的部分（实测 21 pt）；
  拖动窗口宽度时停在顶部的右栏保持在顶部。
