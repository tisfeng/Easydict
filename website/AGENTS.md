# Website maintenance / 官网维护

- Work in website/ for site changes. Keep English and Simplified Chinese routes functional. The site has its own editorial decisions. Never introduce automatic imports or comparisons against app documentation.
- 官网代码在 website/ 下维护，保留中英文入口。官网独立编辑，不自动导入或比对主项目文档。
- Read CONTRIBUTING.md before changes. Run the README checks against a fresh build. Test visible changes at desktop and mobile widths in both languages.
- 修改前阅读 CONTRIBUTING.md。按 README 重新构建并检查。界面改动实测双语桌面与手机布局。
- Keep credentials out of files, logs and PRs. Do not deploy manually or push without authorization. Use dev for daily work and PRs. Only the owner manually merges dev into main. Never push directly to main.
- 凭据不得进入文件、日志或 PR。未经授权不手动部署或推送。日常开发和 PR 使用 dev，通过 CI 后自动发布到 dev.easydict.app。仅由仓库所有者手动将 dev 合入 main 发布正式站，禁止直推 main。
