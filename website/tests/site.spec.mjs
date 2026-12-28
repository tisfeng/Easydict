import { expect, test } from '@playwright/test';
import redirect from '../scripts/redirect-www.mjs';

const dmg = 'https://github.com/tisfeng/Easydict/releases/latest/download/Easydict.dmg';

for (const [root, lang] of [['/', 'en'], ['/zh/', 'zh-Hans']]) {
  test(lang, async ({ page }) => {
    for (const path of ['', 'download/', 'docs/']) {
      const response = await page.goto(root + path);
      expect(response.status()).toBe(200);
      await expect(page.locator('html')).toHaveAttribute('lang', lang);
      await expect(page.locator('h1').first()).toBeVisible();
      if (path !== 'docs/') {
        await expect(page.locator(`a[href="${dmg}"]`).first()).toBeVisible();
      }
      if (path) continue;
      await expect(page.locator(`a[href="${root}download/"]`).first()).toBeVisible();
      for (const width of [1280, 390]) {
        await page.setViewportSize({ width, height: 850 });
        for (const id of ['input', 'mouse', 'shortcut', 'capture', 'silent']) {
          const row = page.locator(`#usage-${id}`);
          await expect(row.locator('h3')).toBeVisible();
          await expect(row.locator('p')).toBeVisible();
          const image = row.locator('img');
          await expect(image).toBeVisible();
          await expect(image).toHaveAttribute('src', `/demos/${id}.gif`);
          await expect(image).toHaveAttribute('loading', 'lazy');
          const ratio = (await image.boundingBox()).width / (await row.boundingBox()).width;
          expect(ratio).toBeGreaterThanOrEqual(width === 390 ? 0.98 : 0.62);
          await image.scrollIntoViewIfNeeded();
          await expect.poll(() => image.evaluate(img => img.naturalWidth)).toBeGreaterThan(0);
        }
      }
      await page.emulateMedia({ reducedMotion: 'reduce' });
      for (const image of await page.locator('.usage img').all()) {
        await image.scrollIntoViewIfNeeded();
        await expect.poll(() => image.evaluate(img => img.currentSrc)).toMatch(/\.webp$/);
      }
    }
  });
}

test('www preserves path and query', () => {
  const response = redirect.fetch(new Request('https://www.easydict.app/zh/?from=test'));
  expect(response.status).toBe(301);
  expect(response.headers.get('location')).toBe('https://easydict.app/zh/?from=test');
});

test.describe('language selection', () => {
  test.use({ javaScriptEnabled: true, locale: 'zh-TW' });

  test('homepage follows the browser until a language is selected', async ({ page }) => {
    await page.goto('/?from=test#how-it-works', { waitUntil: 'commit' });
    await expect(page).toHaveURL('/zh/?from=test#how-it-works');
    await page.getByRole('link', { name: 'English', exact: true }).click();
    await expect(page).toHaveURL('/?from=test#how-it-works');
    await page.goto('/');
    await expect(page.locator('html')).toHaveAttribute('lang', 'en');
    await page.goto('/zh/docs/services/');
    await page.getByRole('link', { name: 'English', exact: true }).click();
    await expect(page).toHaveURL('/docs/services/');
    await page.getByRole('link', { name: '简体中文', exact: true }).click();
    await page.goto('/', { waitUntil: 'commit' });
    await expect(page).toHaveURL('/zh/');
  });

  test('English remains reachable without storage', async ({ page }) => {
    await page.addInitScript(() => Object.defineProperty(window, 'localStorage', {
      get() { throw new DOMException('blocked', 'SecurityError'); },
    }));
    await page.goto('/zh/');
    await page.getByRole('link', { name: 'English', exact: true }).click();
    await expect(page).toHaveURL('/?lang=en');
    await page.locator('.nav-detail').click();
    await expect(page).toHaveURL('/?lang=en#how-it-works');
    await expect(page.locator('html')).toHaveAttribute('lang', 'en');
  });
});
