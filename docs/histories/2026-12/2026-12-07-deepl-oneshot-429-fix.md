## 2026-12-07 | 任务：修复 DeepL Web 翻译 429 限流并优化源语言与回退版本

**Links:** [DLX issue #239](https://github.com/OwO-Network/DLX/issues/239)

### 执行上下文

- **Agent Name:** `Unknown`
- **Model:** `Unknown`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

排查 DeepL Web 翻译切换代理 IP 仍持续返回 `Too many requests. Please slow down and try again later.`（HTTP 429）的原因，并修复问题同时合入中文源语言映射与回退版本号更新两项改进。

### 变更

- 在 `DeepLService+Translate.swift` 新增独立的长期持有 Alamofire `Session`（`kDeepLWebSession`），使用 `URLSessionConfiguration.ephemeral` 并清空 `httpAdditionalHeaders`，将 `performDeepLWebTranslate` 从全局 `AF.request(request)` 切换为 `kDeepLWebSession.request(request)`。
- 在 `oneshotLanguageCode(_:isTarget:)` 中，当 `isTarget == false` 时将 `zh-hans` 与 `zh-hant` 映射为 `"zh"`，目标语言保持 `"zh-Hans"` / `"zh-Hant"`，并将 `zh-hans`、`zh-hant` 与 `en` 分支统一为三元表达式写法，保留 `default: return languageCode.lowercased()`。
- 在 `DeepLWebAppVersionProvider.swift` 将 `kDeepLWebAppVersionFallback` 从 `"26.52"` 更新为当前商店版本 `"26.60"`。

### 设计意图

`AF.request` 使用 `URLSessionConfiguration.af.default`，会在 `httpAdditionalHeaders` 中附加 Alamofire 默认的 `Accept-Encoding`（含 `;q=` 权重）和 `Accept-Language`，当这些头以特定 `NSDictionary` 哈希顺序随 iOS 客户端 `User-Agent` 发出时会被 DeepL `oneshot-free.www.deepl.com` 边缘风控拦截并返回 429。改用清空 `httpAdditionalHeaders` 的 `.ephemeral` 独立 `Session` 可让 CFNetwork 发出原生 Darwin `URLSession` 默认头并隔离历史 `.deepl.com` Cookie，同时保留官方 API Key 路径（`deepLTranslate`）与取消语义不变。

### 验证

- `swiftformat --lint`（`DeepLService+Translate.swift`、`DeepLWebAppVersionProvider.swift`）：通过，0/2 个文件需要格式化。
- `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/DeepLServiceTests CODE_SIGNING_ALLOWED=NO`：通过，6 项测试全部成功，含真实 `DeepLService().validate()`（`1834.7 ms`）；注：本机未加入 `com.izual.Easydict-debug` 描述文件设备列表且本次验证 DeepL 网络请求而非签名权限，故附加 `CODE_SIGNING_ALLOWED=NO`。
- `.agents/scripts/agent-xcodebuild.sh test-without-building -only-testing:EasydictTests/DeepLServiceTests CODE_SIGNING_ALLOWED=NO` 连续复跑 2 次：均通过，6/6 成功（`validatesDeepLService` 分别为 `1743.7 ms`、`2649.2 ms`，无 429）。
- `git diff --check`：通过。
- 基于 `468636735` 完成只读代码审查：无未解决 finding；`kDeepLWebSession` 生命周期、请求取消、语言映射和格式检查均正常。
- 改为统一三元表达式写法后复跑 `.agents/scripts/agent-xcodebuild.sh test -only-testing:EasydictTests/DeepLServiceTests CODE_SIGNING_ALLOWED=NO`：通过，3/3 项成功（总耗时 `2.374 s`，`performDeepLWebTranslate` 耗时 `2357.5 ms`），且 `git diff --check` 通过。
- 未运行：查询窗口交互 UI 实测。

### 受影响文件

- `Easydict/Swift/Service/DeepL/DeepLService+Translate.swift`
- `Easydict/Swift/Service/DeepL/DeepLWebAppVersionProvider.swift`
- `docs/histories/2026-12/2026-12-07-deepl-oneshot-429-fix.md`

### 后续事项

- None
