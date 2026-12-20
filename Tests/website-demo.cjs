// Optional browser checks. See website/README.md for the Playwright setup.
const assert = require('node:assert/strict');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { chromium, webkit } = require('playwright');

const site = process.argv[2] || path.join(__dirname, '../website/index.html');

async function checkDemo(browser, width) {
  const page = await browser.newPage({ viewport: { width, height: 844 }, reducedMotion: 'reduce' });
  page.setDefaultTimeout(5000);
  const problems = [];
  page.on('pageerror', error => problems.push(error.message));
  await page.route(/^https?:/, route => {
    problems.push(route.request().url());
    return route.abort();
  });
  await page.goto(pathToFileURL(site).href);
  await page.evaluate(() => document.fonts.ready);
  const query = page.locator('#query');
  const rows = page.locator('.row');
  const click = selector => page.locator(selector).click();
  const select = (region, name) => page.locator(region).getByRole('button', { name, exact: true }).click();
  const focused = selector => page.locator(selector).evaluate(element => element === document.activeElement);

  const releases = 'https://github.com/Bigsy/mitten/releases/tag/v0.1.0-beta.2';
  const download = page.getByRole('link', { name: 'Download for Mac' });
  assert.ok(await download.isVisible());
  assert.equal(await download.getAttribute('href'), releases);
  assert.equal(await page.locator('#roadmap a').getAttribute('href'), releases);
  await click('.try-demo');
  assert.equal(await rows.count(), 15);
  assert.equal(await page.evaluate(() => document.documentElement.scrollWidth), width);
  await page.locator('#syntax').press('Enter');
  assert.ok(await focused('#examples button:first-of-type'));
  await page.keyboard.press('Enter');
  assert.ok(await focused('#query'));
  assert.equal(await rows.count(), 1);
  await select('#protocols', 'HTTPS');
  await select('#types', 'JSON');
  assert.equal(await query.inputValue(), 'protocol:https type:json app:Parcel status:4xx');

  await click('#saved');
  await click('#save-current');
  await page.keyboard.press('Escape');
  assert.ok(await page.locator('#library').isVisible());
  await click('#save-current');
  await page.fill('#filter-name', 'Test <b>orders</b>');
  await page.locator('#filter-name').press('Enter');
  assert.equal(await page.locator('#presets b').count(), 0);
  await click('#dismiss');
  await click('#clear');
  if (width <= 760) await click('#toggle');
  await select('#shortcuts', 'Test <b>orders</b>');
  assert.match(await rows.textContent(), /422/);

  await click('#edit');
  await page.fill('#quantity', '1');
  await select('.order-form', 'Resend');
  assert.equal(await rows.count(), 16);
  assert.match(await page.locator('#inspector').textContent(), /Original.*422.*Replay.*201/s);
  await select('.pane + .pane', 'Headers');
  assert.match(await page.locator('.pane + .pane pre').textContent(), /Location/);
  await click('#note');
  await page.fill('.note-editor input', 'Retry succeeded');
  await select('.note-editor', 'Save');
  await query.fill('status:500');
  await click('.empty button');
  assert.ok(await focused('#query'));
  assert.equal(await page.locator('.annotation').textContent(), 'Retry succeeded');
  await click('#reset');
  assert.equal(await rows.count(), 15);
  assert.equal(await page.locator('.annotation').count(), 0);
  assert.deepEqual(problems, []);
  await page.close();
  console.log('Passed', browser.browserType().name(), width);
}

(async () => {
  for (const engine of [chromium, webkit]) {
    const browser = await engine.launch();
    try {
      for (const width of [390, 1280]) await checkDemo(browser, width);
    } finally {
      await browser.close();
    }
  }
})().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
