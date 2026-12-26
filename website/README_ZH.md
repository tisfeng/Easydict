# [Easydict 官网](https://easydict.app)

[English](README.md) · [贡献指南](CONTRIBUTING.md)

这里维护 [Easydict](https://github.com/tisfeng/Easydict) 的中英文官网、下载入口和使用指南。官网与 macOS 客户端独立开发。

## 本地开发

推荐 Node.js 24 LTS，文档和测试脚本需要 Python 3.9 或更高版本。

```sh
cd website
npm ci
npm run dev
```

首页按浏览器语言偏好选择中文或英文，手动选择保存在当前站点。直接打开 /zh/ 或具体页面时保留链接的语言。

打开 Astro 输出的地址。英文和中文首页分别为 `/` 和 `/zh/`，在对应路径后追加 `download/` 或 `docs/` 即可查看下载页或指南。下载按钮指向客户端最新稳定版的 GitHub Releases DMG。

```sh
npm run check
npm run build
npm run check:links
npx playwright install --only-shell chromium
npm run check:smoke
npm run preview
```

构建结果位于 `dist/`。预览只在本地运行。语言测试在启用 JavaScript 时检查首页语言选择和手动切换。其余冒烟测试禁用 JavaScript，在桌面和手机宽度下检查中英文首页能否直接看到五项演示，并验证下载入口、指南和重定向。

## 编辑指南

可以直接修改 `src/docs-content/`。官网独立维护，不自动同步或检查与客户端文档的一致性。需要手动导入时，先确认工作区干净，并选定已审阅的客户端版本。

```sh
python3 scripts/sync-docs.py .. <客户端提交或标签>
```

导入会覆盖本地页面。检查差异，保留官网独有内容，核对来源记录 `source.json`、映射 `docs-map.json` 和客户端贡献指南译文 `scripts/contributing.en.md`，然后重新运行上述检查。构建只读取仓库中的文档。

## 预览与正式发布

日常开发和 PR 使用默认分支 `dev`。官网或官网工作流变更通过检查后，由仅允许 dev 的 `github-pages` 环境自动发布到[公开预览站](https://dev.easydict.app/)。预览页设有 noindex，本地可用 `PREVIEW=true npm run build` 复现。发布前核对[预览版本](https://dev.easydict.app/revision.txt)。

仅由仓库所有者手动将 `dev` 按客户端发布流程合入 `main`。PR 只执行检查，禁止直推 main。

[Website CI](../.github/workflows/website.yml) 检查两个分支中涉及官网或官网工作流的 PR 和推送。仅 main 官网或官网工作流变更通过检查后，生产任务才会串行执行，核对最新提交并将本次构建产物发布到 Cloudflare Workers Static Assets。可通过 [revision.txt](https://easydict.app/revision.txt) 核对线上提交。如需回退，在 dev 上撤销对应改动并重新发布。

GitHub 的 website-production 环境仅允许 main。环境密钥为 `CLOUDFLARE_API_TOKEN`，变量为 `CLOUDFLARE_ACCOUNT_ID`。独立的 www Worker 永久重定向到主域名，保留路径和查询参数。仅当 `wrangler.www.jsonc` 或 `scripts/redirect-www.mjs` 相对上次成功部署有变更时才更新它。

## 许可和素材

网站代码采用 [GPL-3.0](../LICENSE)。五项演示来自 [Easydict 使用方式](https://github.com/tisfeng/Easydict/blob/dev/README_ZH.md)及其关联素材，优化后的动图与减少动态效果用的静态图位于 `public/demos/`。首页使用提供的明暗主题截图，应用图标来自 Easydict 2.27.0。第三方素材、商标及截图遵循各权利人的许可。
