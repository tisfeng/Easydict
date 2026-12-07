# Electron/TypeScript 专项规则

仅在目标代码包含 Electron、TypeScript、React、IPC、preload 或 renderer 时加载；项目自身的 `AGENTS.md`、构建配置和安全模型优先。

## TypeScript 与模块边界

- 遵循仓库的 TS 版本、`tsconfig`、模块边界与导入规则，不假设固定构建工具。
- 保持公开 API、序列化格式、错误语义和运行时行为，不通过放宽类型、新增 `any`、无根据断言、非空断言或忽略指令掩盖不确定性；在交付边界做类型收窄和输入校验。
- 重构异步流程时保留错误传播、取消、竞争顺序、重复调用和资源释放语义。

## Electron 进程与 IPC

- 保持 main、preload 与 renderer 边界及既有 `contextIsolation`、`sandbox`、`Node integration`、`contextBridge` 策略；preload 只暴露最小 API，不将文件系统、进程、环境变量、凭据或未校验输入直接引入 renderer。
- 保留 IPC channel 名称、方向、payload/响应结构、序列化限制与错误语义（同时检查发送方、preload 与处理方），不为了减少封装跨越信任边界或绕过权限检查。

## React、生命周期与验证

- 保持组件身份、状态所有权、key 稳定性、可访问性与 effect/IPC/store 订阅清理对称，避免重挂载或窗口重建重复监听；只为改善职责或复用性拆分组件。
- 保留 `BrowserWindow`、`WebContents`、session、tray/menu 所有权及定时器、`AbortController`、文件句柄与后台任务的退出收尾，不擅改启动、单实例或退出时序。
- 使用项目声明的包管理器与构建/测试入口，修改 IPC 时端到端验证发送方、preload、处理方及构建产物，并记录未覆盖的真实 GUI/打包行为限制。
