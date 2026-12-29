## 2026-12-07 | 任务：区分 DeepL 网页接口迁移与请求头导致的限流

- **Links:** [08-15 网页接口迁移](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-08/2026-08-15-deepl-oneshot-migration.md)、
  [09-29 版本查询](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-09/2026-09-29-deepl-app-version-lookup.md)、
  [12-07 请求头对照](https://github.com/tisfeng/Easydict/blob/3c955a495cd4c0a99aab3506cbf01c6ed3ff73f3/docs/histories/2026-12/2026-12-07-deepl-oneshot-429-fix.md)
- **Context:** `Unknown / Unknown / macOS 27.2.1 / Xcode 27.2 (27B52)`

### 目标

网页翻译先后出现 503 和持续的 429。切换出口后仍失败，需要分开检查接口、版本和实际发出的请求。

### 关键决策与变更

- 8 月旧 JSON-RPC 请求返回 503，网页翻译改走 oneshot，保留独立的官方密钥路径。
- 9 月改从 Apple Lookup 获取营销版本，校验应用身份及版本格式。构建号无法由该字段推导。请求体和 User-Agent 应使用同一版本。
- 12 月发现 Alamofire 默认会话会额外注入带权重的 Accept-Encoding 和 Accept-Language。排障时需检查会话级请求头。
- 网页请求改用独立的临时会话配置，清空附加头。简繁中文作为源语言都传 zh，作为目标语言保留简繁区分。

### 验证

8 月单次请求返回 200，当时工程编译受阻。9 月 6 项测试通过，覆盖真实翻译。
12 月修改后多次通过服务验证，最终精简后的 3 项测试通过。未实测查询窗口，不能据此判断所有 429 都有相同原因。
