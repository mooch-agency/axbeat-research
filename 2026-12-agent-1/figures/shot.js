// Turns each figure into a PNG at twice its size. Needs Playwright and the Inter font.
const { chromium } = require('playwright');
(async () => {
  const browser = await chromium.launch();
  const page = await browser.newPage({ deviceScaleFactor: 2 });
  for (const name of ['gas-saved', 'runs-passed', 'off-script', 'cost', 'how-it-works']) {
    await page.goto(`file://${__dirname}/${name}.html`);
    await page.evaluate(() => document.fonts.ready);
    await page.locator('svg').screenshot({ path: `${__dirname}/${name}.png` });
  }
  await browser.close();
})();
