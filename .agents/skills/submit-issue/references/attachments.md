# Easydict Issue 附件交付与补传恢复

仅当 Issue 涉及截图、录屏或日志压缩包时读取（支持的媒体格式及最多 50 个附件限制由 [`submit_issue.py`](../scripts/submit_issue.py) 校验）。

1. **预览前先盘点现有媒体与文字说明**：
   - 已有可用 HTTPS 图片 URL：传 `--has-screenshots` 与 `--screenshot '描述' URL`。
   - 已有本地截图或录屏文件（`.png` / `.jpg` / `.mp4` / `.mov` 等）：`plan` 阶段传 `--has-screenshots`（或先在描述中注明），`apply` 阶段传 `--screenshot-file '描述' PATH`。
   - 无 UI 截图的纯日志/静默失败类 Bug（如不弹窗无反馈）：传 `--screenshot-note '无截图：...'`，说明为何没有截图并在 `--logs` 中附关键日志片段。
   - 确认需要截图但尚缺（或仅部分到位）：传 `--has-screenshots`（或 `--screenshots-incomplete`）保留补图提示。
2. **原地图片嵌入**：`apply` 传入本地图片 `--screenshot-file` 时，脚本会将图片暂存到临时 `attachments/` 目录并在 `### 截图` / `### Screenshot` 区块插入相对引用，由 `gh issue create --attach` 自动重写为 GitHub 上传 URL；视频文件则由 `gh` 追加为内嵌播放器。
3. **日志压缩包限制**：`gh issue create --attach` 不支持 `.zip`、`.log`、`.txt` 等日志/压缩包文件。将脱敏后的关键错误摘要写入 `--logs`；如需完整日志压缩包（菜单栏图标 -> 帮助 -> 导出日志），在交付回执中提示用户在 GitHub Issue 网页编辑器拖放上传。
4. **部分失败或建后补传恢复**：若部分附件上传失败（脚本返回 `issue_url` 与 `attachment_warning`）或需建后补图，禁止新建第二个 Issue；先 `gh issue view` 检查正文，在 GitHub 网页上传媒体取得 URL 后，用 `gh issue edit <number> --repo tisfeng/Easydict --body-file <file>` 更新正文并核对页面渲染。
