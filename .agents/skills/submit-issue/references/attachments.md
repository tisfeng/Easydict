# Easydict Issue 附件交付与补传恢复

仅当 Issue 涉及截图、录屏或日志压缩包时读取（支持的媒体格式及最多 50 个附件限制由 [`submit_issue.py`](../scripts/submit_issue.py) 校验）。

1. **预览前先盘点现有媒体与文字说明**：
   - 已有可用 HTTPS 图片 URL：传 `--has-screenshots` 与 `--screenshot '描述' URL`。
   - 已有本地截图或录屏文件（`.png` / `.jpg` / `.mp4` / `.mov` 等）：`plan` 阶段传 `--has-screenshots`（或先在描述中注明），`apply` 阶段传 `--screenshot-file '描述' PATH`。
   - 无 UI 截图的纯日志/静默失败类 Bug（如不弹窗无反馈）：传 `--screenshot-note '无截图：...'`，说明为何没有截图，仍须附带日志 ZIP。
   - 确认需要截图但尚缺（或仅部分到位）：传 `--has-screenshots`（或 `--screenshots-incomplete`）保留补图提示。
2. **原地图片嵌入**：`apply` 传入本地图片 `--screenshot-file` 时，脚本会将图片暂存到临时 `attachments/` 目录并在 `### 截图` / `### Screenshot` 区块插入相对引用，由 `gh issue create --attach` 自动重写为 GitHub 上传 URL；视频文件则由 `gh` 追加为内嵌播放器。
3. **Bug 日志 ZIP 必填**：
   - 通过菜单栏「帮助 → 导出日志」获取原始 ZIP。用 `plan --logs <本地路径>` 预览和查重。已有 GitHub 附件时可直接使用其 URL。
   - `gh issue create --attach` 仅支持图片和视频。获准提交并上传后，在目标仓库的 GitHub 新建 Issue 编辑器中拖入原始 ZIP，等待上传完成，复制生成的 Markdown 中的附件 URL，不提交网页表单。已有有效链接时复用，避免重复上传。
   - 用 `apply --logs <附件 URL>` 提交。脚本流式下载 ZIP（上限 100 MiB），只检查目录中是否有非空且未加密的 `.log`、`.ips` 或 `.crash` 文件，不解压正文、不验证内容 CRC、不更改压缩包。上传或校验失败时停止，不能先建 Issue 再补日志。若写后回读失败，核对原 Issue，禁止重复新建。
4. **部分失败或建后补传恢复**：若部分附件上传失败（脚本返回 `issue_url` 与 `attachment_warning`）或需建后补图，复用时本地文件不会上传，需检查 attachment_warning 和 needs_screenshots。禁止新建第二个 Issue；先 `gh issue view` 检查正文，在 GitHub 网页上传媒体取得 URL 后，用 `gh issue edit <number> --repo tisfeng/Easydict --body-file <file>` 更新正文并核对页面渲染。
