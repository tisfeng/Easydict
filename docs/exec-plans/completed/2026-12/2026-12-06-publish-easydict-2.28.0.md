# 正式发布 Easydict 2.28.0 beta

- 状态：completed
- 创建日期：2026-12-06
- 负责人：Codex
- 关联 Issue/PR：[2.28.0 Release](https://github.com/tisfeng/Easydict/releases/tag/2.28.0) 的已冻结 changelog。

## 执行上下文

- **Agent Name:** `Codex`
- **Model:** `GPT-6`
- **Environment:** `macOS 27.2.1 / Xcode 27.2 (27B52)`

## 背景

现有 2.28.0 beta 草稿为 build 71，2.27.0 beta 是公开更新流的当前版本。用户已授权正式发布。

## 目标与范围

- 目标结果：公开现有草稿，验证 GitHub 下载与 Sparkle 更新，把 2.27.0 提升为稳定版，完成关联 Issue 与 PR 跟进。
- 允许修改路径：按发布工具纳入冻结的 `appcast.xml`、`changelog/2.28.0.md` 和已提交的开发历史。完成后记录计划和 history。
- 同任务 history：`docs/histories/2026-12/2026-12-06-publish-easydict-2.28.0.md`。
- 用户限制：发布现有草稿及安装包。
- 非目标：重建安装包或安装到本机。
- 验收标准：公开下载安装包、两代 Sparkle 渠道和 Issue 跟进可复核。

## 工作计划

1. 验证草稿身份、冻结安装包、正文、Tag、认证和合并。
2. 执行发布流程，验证公开下载与 Sparkle。
3. 根据冻结范围完成通知、关闭和本地收尾，保存历史。

## 风险与决策

- 发布要求主工作树干净，执行计划在运行时保存于忽略目录，完成后归档。
- 沿用已冻结的资料。GitHub Raw 边缘缓存返回旧 feed 时，待客户端使用的地址更新后恢复原运行。

## 进度

- [x] 核对草稿、正文、安装包、认证和合并。
- [x] 正式发布并验证公开状态。
- [x] 完成 Issue 跟进和本地清理。

## 验证

- 草稿 ID 470420957、build 71、beta 渠道及冻结的 ZIP、DMG、SHA256SUMS 已核对。

- GitHub 匿名完整下载 2.28.0 ZIP、DMG 和校验文件，两份安装包 SHA-256 与公开校验文件一致。
- 公开 Sparkle feed 确认 2.28.0 build 71 beta 和 2.27.0 build 70 stable，两代 ZIP 分别通过上一版本公钥验签。
- `publish-20261205T180146Z-73f109f5` 验证和清理完成。3 个 Issue 通知后关闭，1 个已关闭 Issue 补发通知，3 个 PR 各发 1 条通知。逐项复查了远程状态。
- 临时发布分支和该版本的生成目录已清理。单独保留了发布清理脚本无法识别的旧依赖预热目录。

## 完成条件

- 发布、验收和跟进均有可复核的证据并记录历史。
