## 2026-12-03 | 任务：新增「简体中文与繁体中文视为同一语言」设置

**Links:** None

### 执行上下文

- **Agent Name:** `Claude Code`
- **Model:** `claude-opus-5-5`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

第一语言为简体中文、第二语言为英文时，输入繁体中文会被翻译成简体中文。用户希望简体和繁体中文输入都翻译成第二语言（英文），其他语言仍翻译成第一语言。

### 变更

- 新增设置 `treatChineseVariantsAsSameLanguage`（默认关闭），在「通用 → 查询语言」中以开关显示。
- `EZLanguageManager userTargetLanguageWithSourceLanguage:` 在开关打开、第一语言与源语言都是简体或繁体中文、且第二语言不是简体或繁体中文时，把源语言视同第一语言，目标语言取第二语言。
- `Localizable.xcstrings` 新增开关文案的全部现有 locale。
- `StreamService+OCRTranslation.swift` 的 OCR 与翻译合并请求改用同一目标语言规则：提示词在开关生效时把简体和繁体都视为第一语言，结果语言直接取 `userTargetLanguageWithSourceLanguage:`。

### 设计意图

默认关闭，不改变现有用户的行为。只合并简体与繁体中文，文言文仍按原规则翻译成第一语言（例如文言文翻成白话）。第二语言本身是简体或繁体中文时不生效，避免把繁体输入的目标语言回退到英文这类意外结果。

### 验证

- `.agents/scripts/agent-xcodebuild.sh build CODE_SIGNING_ALLOWED=NO`：BUILD SUCCEEDED。
- `jq -e . Easydict/App/Localizable.xcstrings`：通过。
- `git diff --check`：通过。
- 手动检查：在本机构建版本中打开开关，第一语言简体中文、第二语言英文，分别输入简体、繁体、英文，核对目标语言（结果见 PR 描述）。
- OCR 合并翻译：用一次性临时测试核对开关开、关及第二语言为繁体等 7 种组合的结果语言和提示词，通过后已删除；未用真实服务发起截图翻译请求。
- 12-17 同步 dev：设置页改版后，开关随语言选项迁到 `TranslationTab` 的「查询语言」一节（第一、第二语言下方）；`Localizable.xcstrings` 冲突按 dev 版本保留，再补回本功能的一条文案。
- 12-17 按 Codex 意见（ui-design「动态隐藏无关控件」）：仅当第一语言为简体或繁体中文、第二语言不是中文时显示开关，其余语言对隐藏该行但保留已存的值；`OCRTranslationRoutingTests` 新增 6 种语言对的显隐判断测试。
- 12-17 按维护者意见：截图请求只在目标语言为自动、且第一/第二语言组合适用时才因切换开关失效；手动指定目标语言（如日文）或组合不适用时保留请求。适用规则统一为 `EZLanguageManager canTreatChineseVariantsAsSameLanguageWithFirstLanguage:secondLanguage:`，目标语言判断、设置页显隐与请求失效共用同一处。
- 请求过程中切换开关：`OCRTranslationRoutingTests` 新增测试，核对开关变化后捕获的语言偏好不再相等，正在进行的截图请求因此失效。
- 12-20 同步 dev 的 Swift 重构（#1466）：`EZLanguageManager` 已删除，规则移入 `LanguagePreferences`（`target(for:)`、`languagesTreatedAsFirst`、`canTreatChineseVariantsAsSameLanguage(pair:)`），文本查询、截图翻译的提示词与结果语言、设置页显隐、请求失效共用这一处；上文提到的 `EZLanguageManager` 方法以此为准。`DiagnosticSettings` 同步导出该开关。`LanguagePreferencesTests` 新增目标语言（开关开、关及不适用组合）与显隐的参数化测试。

### 受影响文件

- `Easydict/App/Localizable.xcstrings`
- `Easydict/Feature/Configuration/Defaults.Keys+Extension.swift`
- `Easydict/Feature/Configuration/MyConfiguration.swift`
- `Easydict/Model/LanguagePreferences.swift`
- `Easydict/Model/OCRTranslationRequest.swift`
- `Easydict/Service/OpenAI/StreamService+OCRTranslation.swift`
- `Easydict/Utility/Logging/DiagnosticSettings.swift`
- `Easydict/View/SettingView/Tabs/TabView/TranslationTab.swift`
- `EasydictTests/Feature/OCR/OCRTranslationRoutingTests.swift`
- `EasydictTests/Model/LanguagePreferencesTests.swift`

### 后续事项

- 未用真实服务验证截图翻译请求进行中切换开关的时序。
