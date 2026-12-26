# [Easydict Website](https://easydict.app)

[简体中文](README_ZH.md) · [Contributing](CONTRIBUTING.md)

The bilingual product site for [Easydict](https://github.com/tisfeng/Easydict), a dictionary and translator for macOS. The site has its own build and editorial workflow.

## Local development

Use Node.js 24 LTS (or Node.js 22.23.4 and later on the 22.x LTS line). The documentation scripts use Python 3.9 or later.

```sh
cd website
npm ci
npm run dev
```

The home page follows browser language preferences. A manual choice is saved for this site. Direct Chinese and deep links keep their language.

Open the local URL printed by Astro. English lives at `/`, Simplified Chinese at `/zh/`, and their download pages at `/download/` and `/zh/download/`. The full usage guides start at `/docs/` and `/zh/docs/`.

```sh
npm run check
npm run build
npm run check:links
npx playwright install --only-shell chromium
npm run check:smoke
npm run preview
```

Astro writes the static build to `dist/`. The preview runs locally and does not deploy. The download button uses the app’s stable GitHub Releases DMG link.

## Update the public docs

Edit the site independently, including guides in `src/docs-content/`. There is no automatic import or parity check against app docs. For an optional manual refresh, start with a clean tree and a reviewed revision of the app:

```sh
python3 scripts/sync-docs.py .. <app-commit-or-tag>
```

The importer overwrites local pages. Review the diff, restore site-specific edits and check `source.json`, `docs-map.json` and the translated app guide in `scripts/contributing.en.md`. Repeat the checks above. Builds use the checked-in content.

## Preview and production

Use the default branch `dev` for daily work and PRs. Website changes pushed to `dev` publish a public, noindex [GitHub Pages preview](https://dev.easydict.app/) via the dev-only `github-pages` environment. Run `PREVIEW=true npm run build` locally to reproduce it. Check [preview revision](https://dev.easydict.app/revision.txt) before release.

The owner manually merges `dev` into `main` following the app release process. PRs only run checks. Never push directly to `main`.

[Website CI](../.github/workflows/website.yml) checks site and workflow changes in PRs and pushes for both branches. Chromium verifies both languages and the five visible demos without JavaScript at desktop and phone widths. Only successful main pushes can publish. The serialized production job checks the current head and deploys the CI artifact to Cloudflare Workers Static Assets. Verify [revision.txt](https://easydict.app/revision.txt) against the commit. To roll back, revert on dev and release again.

Keep `CLOUDFLARE_API_TOKEN` (secret) and `CLOUDFLARE_ACCOUNT_ID` (variable) in the main-only GitHub website-production environment. The separate www Worker redirects to the apex with path and query intact. Only changes to `wrangler.www.jsonc` or `scripts/redirect-www.mjs` since the last successful push deployment trigger its publication.

## Product assets

The five GIFs come from the “Usage” section of the [Easydict README](https://github.com/tisfeng/Easydict/blob/dev/README_ZH.md) and its linked assets. The website keeps the optimized GIFs and reduced-motion stills in `public/demos/`.

The homepage uses two supplied screenshots of the same translation in light and dark mode. The app icon comes from Easydict 2.27.0 on macOS.

Website code is licensed under [GPL-3.0](../LICENSE). Third-party assets, marks and screenshots remain subject to their respective owners’ terms.
