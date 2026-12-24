## 2026-12-24 | 任务：拆分 MDict 渲染、资源授权与 Anki 导出

- **Links:** [PR #1431](https://github.com/tisfeng/Easydict/pull/1431)
- **Context:** Codex / GPT-6 / macOS 27.2.1 / Xcode 27.3

### 目标

让带样式和音频的本地词典稳定显示，限制配套文件读取范围，并防止导出卡片携带可执行内容。

### 关键决策与变更

- MDictDictionary 保留检索和重定向逻辑，MDictEntryRenderer 按词条顺序处理资源。
  MDictMarkup 识别标签和原始文本区域，避免把脚本中的片段当作正文改写。
- 原先用同一条正则识别注释和媒体赋值，JavaScript 正则中的转义斜杠会吞掉同一行后续绑定。
  MDictScript 按词法和调用位置区分正则、除法、注释及字符串。写入 HTML 的字面量复用 MDictMarkup 的属性处理，
  共享外层预算；不递归展开脚本，不执行词典代码来推断动态路径。
- 多词典共用 32 MiB 的页面资源额度，耗尽时仍显示后续释义。缓存命中和首次读取按相同规则计费，
  避免 UTF-16 样式表在重复查询时消失。媒体分类计费，避免一种资源耗尽其他类别的额度。
- 额外文件授权绑定 MDX 文件身份。原路径换书后重新导入需确认是否沿用授权，撤权时淘汰旧实例和在途结果。
  多本词典仍共用页面，页面脚本能看到已嵌入的内容。
- Anki 的词典 HTML 和完整结果共用基本排版白名单。展开折叠释义，去除脚本、样式、媒体及属性。
- 部分 MDD 省略 Encoding。此时 Library_Data 的键按 UTF-16LE 解码，MDX 仍默认 UTF-8。
  未获授权、缺失或超额的本地样式表引用会被移除，避免 WebKit 无法显示其余正文。

### 验证

- 使用可信 dev 工程预解析相同的依赖并复用锁定的 SwiftFormat 缓存。外层沙箱限制网络、用户目录和个人钥匙串，
  只允许系统信任校验，Swift 前端在该沙箱内运行宏，避免重复创建沙箱。Debug build-for-testing 通过，项目警告为零。
- 在隔离进程加载本次构建的应用动态库和测试包，MDict 与 Anki 定向测试 38 项通过。
  用 [PyGlossary 样本](https://github.com/ilius/pyglossary/tree/master/tests/data) 复现缺失编码问题，两组归档均能读取音频字节。
- 测试宿主调用应用入口并使用同一组 MDX、MDD 和 CSS。dev 的 apple 查询未显示正文，候选版显示完整释义，
  WAV 播放到 0.3 秒末尾。撤权后再次查询仅移除额外样式，替换词典后分别验证取消及允许复用授权。
- 用相同 MDX/MDD 在隔离 Debug 宿主中对照 `18cb7688`。正则后的图片赋值、`document.write` 和 `innerHTML`
  三处图片的 WebKit 自然宽度均从 0 恢复为 28 像素。新增三项回归测试在旧版全部失败，重构后均通过。
