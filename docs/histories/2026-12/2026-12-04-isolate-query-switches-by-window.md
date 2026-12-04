## 2026-12-04 | 任务：隔离各窗口的服务查询开关

**Links:** [Scoco 源提交](https://github.com/iftechio/Scoco/commit/2e59f7f48f0489690b1cdfdd6cfc1265f989e185)

### 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

### 用户请求

移植已确认的 F8，修复加载侧悬浮窗口或迷你窗口的服务配置时覆盖主窗口查询开关的问题。

### 变更

- 在 `LocalStorage.updateServiceInfo` 中先设置窗口类型和服务实例 UUID，再应用已保存的服务开关。

### 设计意图

`enabledQuery` 的 setter 会立即按实例当前的窗口类型和 UUID 保存开关。先设置这两个字段，写入就会落到正确的配置键。复用现有服务工厂、持久化键和旧配置读取路径。

### 验证

- Debug 构建及签名检查通过。本机开发描述文件未包含当前 Mac，验收使用本地临时签名。
- 变更文件的严格 SwiftLint 检查及 `git diff --check` 通过。
- 从设置页分别加载侧悬浮和迷你窗口的苹果词典及两个自定义服务实例。对比三个窗口的九条查询开关记录，值和实例归属均未变化。
- 主窗口输入 `hello` 后，苹果词典自动显示释义。主动关闭查询后，重启并再次查询，苹果词典保持折叠。关闭自定义实例 B 时，仅该实例的主窗口记录改变。验收后退出 Debug 实例并核对原偏好已恢复。

### 受影响文件

- `Easydict/Swift/Service/Model/Storage/LocalStorage.swift`

### 后续事项

- 此前已被覆盖的偏好缺少原始值，需要按用户偏好手动恢复。
