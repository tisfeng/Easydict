## 2026-09-08 | 任务：迁移 OpenAI SDK 时保留请求语义

- **Links:** [09-08 SDK 迁移](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-08-macpaw-openai-semantic-port.md)
- **Context:** `原记录未注明执行环境`

### 目标

切换到 MacPaw/OpenAI 时，第三方兼容服务仍需按原来的认证、地址和流式协议收发。

### 关键决策与变更

- 项目负责传输层，保留精确 endpoint、Bearer、Azure api-key 和免密钥请求。SDK 的默认编码可能改变原先省略的请求字段。
- SSE 必须保留空行分帧，不能把每行当成独立事件。按状态码和 MIME 类型分类响应，非成功响应读取有上限的错误体，保留服务端诊断。

### 验证

首轮两个套件 6 项通过。审查又发现空行分帧和错误体丢失，修复后重新验证。
这些测试未覆盖真实第三方账号、代理和网络环境下的端到端兼容性。
