## 2026-11-22 | 任务：有道词典的解析兼容与即时显隐

- **Links:** [09-22 移除 V2](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-22-remove-deprecated-youdao-v2.md)、
  [11-22 例句与释义](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-11/2026-11-22-youdao-examples-collins.md)
- **Context:** `Claude Code / claude-opus-5-5 / macOS 26.6.2 / Xcode 27.2 (27B52)`

### 目标

已有响应包含柯林斯释义和双语例句。增加展示时要保证可选字段异常不会让基础释义消失。

### 关键决策与变更

- 清掉不再调用的 V2 解析链后，继续从 V4 的现有响应取值，不为展开卡片增加请求。
- 对形态不稳定的语域标签宽松解码。中文查询可能只有双语例句，两组内容分别控制。
- 保存完整解析结果，在展示阶段应用开关。展开、折叠和重新显示时按当前开关重排，避免开关关闭时丢弃数据。

### 验证

核对打包产物已没有旧样本。实测已打开及折叠的卡片切换显示、滚动条出现后的宽度。服务响应过快，未复现加载中切换。
