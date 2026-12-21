const assert = require('node:assert/strict');
const { chromium } = require('../../assets/node_modules/playwright');

const timeout = 15_000;
const iframeSelector = '#tymeslot-modal iframe[title="Booking Widget"]';
const fixtureOrigins = ['https://allowed.example.net', 'https://denied.example.net'];

/** Checks the rendered theme and decodes the exact stored logo from the release. */
async function checkBrand(document, release, username, theme, expectedLogo, primary) {
  const root = document.locator(`html.scheduling-app.${theme}-theme`);
  await root.waitFor({ state: 'attached', timeout });
  // The disposable release finishes its availability read before joining.
  await root.locator('[data-phx-main].phx-connected').waitFor({ timeout });
  const pageUrl = new URL(await root.evaluate(() => window.location.href));
  assert.equal(pageUrl.origin, release.origin);
  assert.equal(pageUrl.pathname, `/${username}`);
  if (process.env.RPC_BROWSER_BRAND) {
    const meta = document.locator('meta[property="og:site_name"]');
    assert.equal(await meta.getAttribute('content'), process.env.RPC_BROWSER_BRAND);
  }

  if (primary) {
    const color = await root.evaluate(element => getComputedStyle(element).getPropertyValue('--theme-primary').trim());
    assert.equal(color, primary);
  }

  const logo = root.getByTestId('theme-logo');
  if (!expectedLogo) {
    assert.equal(await logo.count(), 0);
    return;
  }

  await logo.waitFor({ state: 'visible', timeout });
  const image = await logo.evaluate(async element => {
    await element.decode();
    return { url: element.currentSrc, width: element.naturalWidth, height: element.naturalHeight };
  });
  const url = new URL(image.url);
  assert.equal(url.origin, release.origin);
  assert.equal(url.pathname, expectedLogo);
  assert(image.width > 0 && image.height > 0);
}

/** Serves the fixture HTML only. Tymeslot supplies the widget, frame policy, and assets. */
async function visitFixture(page, origin, release, username) {
  await page.route(`${origin}/`, route => route.fulfill({
    contentType: 'text/html',
    body: `<!doctype html><html lang="en"><head><title>Tymeslot popup fixture</title></head><body>
      <script src="${release.origin}/embed.js"></script>
      <script>TymeslotBooking.initFloating(${JSON.stringify(username)})</script></body></html>`,
  }));
  await page.goto(origin, { timeout });
}

/** Saves a custom palette through the real, authenticated dashboard. */
async function saveDashboardPalette(page, release) {
  await page.goto(new URL('/auth/login', release).href, { timeout });
  await page.locator('[data-phx-main].phx-connected').waitFor({ timeout });
  if (process.env.RPC_BROWSER_BRAND) {
    const brand = process.env.RPC_BROWSER_BRAND;
    assert((await page.title()).endsWith(` · ${brand}`));
    const wordmark = page.getByRole('img', { name: brand, exact: true });
    await wordmark.evaluate(element => element.decode());
    const asset = await page.request.get(new URL('/images/brand/logo-with-text.svg', release).href);
    assert(asset.ok());
    assert((await asset.text()).includes(`<title>${brand}</title>`));
    const favicon = await page.locator('link[rel="icon"]').getAttribute('href');
    assert(favicon);
    const icon = await page.request.get(new URL(favicon, release).href);
    assert(icon.ok());
    assert((await icon.text()).includes(`<title>${brand}</title>`));
  }
  await page.locator('input[name="email"]').fill(process.env.RPC_BROWSER_OWNER);
  await page.locator('#password-input').fill(process.env.RPC_BROWSER_PASSWORD);
  await page.locator('button[type="submit"]').click({ timeout });
  await page.waitForURL(url => url.pathname.startsWith('/dashboard'), { timeout });

  await page.goto(new URL('/dashboard/pages/customize/3', release).href, { timeout });
  await page.locator('[data-phx-main].phx-connected').waitFor({ timeout });
  await page.locator('button[phx-click="theme:toggle_palette_picker"]').click({ timeout });
  await page.locator('#custom-palette-picker').waitFor({ timeout });
}

/** Opens the floating widget against a running release and checks browser enforcement. */
async function checkBookingPage() {
  const [outcome, username, expectedLogo, theme = 'paper', primary] = process.argv.slice(2);
  assert(['allowed', 'denied', 'direct', 'dashboard-seed'].includes(outcome));
  assert(/^[a-z0-9-]+$/.test(username));
  assert(/^[a-z0-9-]+$/.test(theme));
  assert(!primary || /^#[a-f0-9]{6}$/.test(primary));
  assert(!expectedLogo || expectedLogo.startsWith('/uploads/'));
  assert(outcome !== 'allowed' || expectedLogo);

  const release = new URL(process.env.RPC_BASE_URL);
  assert(['localhost', '127.0.0.1'].includes(release.hostname));
  const embedded = ['allowed', 'denied'].includes(outcome);
  const origin = process.env.RPC_EMBED_ORIGIN || `https://${outcome}.example.net`;
  assert(!embedded || fixtureOrigins.includes(origin));

  const browser = await chromium.launch();
  try {
    const context = await browser.newContext({ colorScheme: 'light' });
    if (embedded) {
      // The disposable release exposes its port only on loopback. Grant
      // access to that address space for this fixture origin so Chromium
      // reaches the application's frame-ancestors check.
      await context.grantPermissions(['local-network-access'], { origin });
    }
    const page = await context.newPage();
    if (outcome === 'dashboard-seed') {
      await saveDashboardPalette(page, release);
      return;
    }
    if (outcome === 'direct') {
      await page.goto(new URL(`/${username}`, release).href, { timeout });
      await checkBrand(page, release, username, theme, expectedLogo, primary);
      return;
    }

    await visitFixture(page, origin, release, username);
    const button = page.locator('#tymeslot-floating-button');
    if (outcome === 'denied') {
      // Attach before the click so the refusal cannot race the test observer.
      // Some denial paths send both headers and Chromium can report either.
      await Promise.all([
        page.waitForEvent('console', {
          predicate: message => message.type() === 'error' &&
            /frame-ancestors|x-frame-options/i.test(message.text()),
          timeout,
        }),
        button.click({ timeout }),
      ]);
      const denied = page.frameLocator(iframeSelector);
      assert.equal(await denied.locator('html.scheduling-app').count(), 0);
    } else {
      await button.click({ timeout });
      await checkBrand(page.frameLocator(iframeSelector), release, username, theme, expectedLogo, primary);
    }
  } finally {
    await browser.close();
  }
}

checkBookingPage().catch(() => {
  // Playwright assertion output can include browser responses. Print a fixed
  // diagnostic and keep browser traces out of CI logs.
  process.stderr.write('Packaged booking popup assertion failed.\n');
  process.exitCode = 1;
});
