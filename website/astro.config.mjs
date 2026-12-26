import { defineConfig } from 'astro/config';

export default defineConfig({
  site: process.env.PREVIEW === 'true' ? 'https://dev.easydict.app' : 'https://easydict.app',
  trailingSlash: 'always',
  devToolbar: { enabled: false },
});
