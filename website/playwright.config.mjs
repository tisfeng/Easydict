import { defineConfig } from '@playwright/test';

export default defineConfig({
  testDir: './tests',
  use: {
    baseURL: 'http://127.0.0.1:43197',
    javaScriptEnabled: false,
  },
  webServer: {
    command: 'python3 -m http.server 43197 --bind 127.0.0.1 --directory dist',
    url: 'http://127.0.0.1:43197/',
  },
});
