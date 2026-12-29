# MDictReader

`MDictReader` 承载 MDX/MDD 二进制格式读取层，屏蔽 header、key/record block、压缩块和加密 key index 等细节，支持按 key 查询文本（`lookup` / `lookupAll`）或二进制资源（`lookupData` / `lookupAllData`）。

## 核心设计不变量

- **延迟按需解压**：初始化时只解析并复用 header、key block 首尾边界与 `RecordBlockRange`，不展开整本词典或建立全量 key index；查询先按 key block 边界二分，未命中时再线性扫描轻量边界，仅解压并精确过滤命中的少量 block（兼容内部未严格排序的词库）。
- **缓存失效条件**：`MDictMetadataCache` 将轻量索引持久化到 Application Support，按文件路径、大小、修改时间与 schema version 校验失效；schema 升级时直接忽略旧缓存并重建。
- **格式与加密校验**：头部解析拒绝所有 key-header encrypted bit 被置位的文件；按 8 字节 block header 判定 `none` / `zlib` / `LZO` 压缩方式（不依赖尺寸启发式），必要时通过 `MDictRIPEMD128` 解密 `Encrypted=2` key block info。

## 调试入口

以下方法均属于 `MDictReader`，按职责分布在不同扩展中。

- 头部或编码异常时，检查 `parseHeader` 和 `readAttribute`。
- 查词无结果时，检查 `matchingKeyBlockIndexes` 的边界定位、`scannedKeyBlockIndexes` 的兜底扫描及大小写配置。
- 记录错位时，检查 `recordSpan(for:)` 和 `RecordBlockRange`。解压或越界错误从 `decompressBlock` 和 `ensureAvailable` 排查。
- `Encrypted=2` 解析异常时，检查 `decryptKeyBlockInfo` 与 `MDictRIPEMD128` 的调用位置。
