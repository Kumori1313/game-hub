import { expect, test } from '@playwright/test';

test.skip(process.env.TEST_LAST_SHELL !== 'true', 'Requires Last Shell on http://127.0.0.1:5180/last-shell/.');

// Two guests meet in a hub lobby, the match opens in both frames, and they
// play until it ends. Each shot is chosen in the frame's own interface.
const arenas = [['bunker', 'Flooded Bunker'], ['casino', 'Abandoned Casino'], ['ship', 'Storm Cargo Ship'], ['saloon', 'Frontier Saloon']];
for (const [arena, arenaName] of arenas) test(`Last Shell: two players finish a match from a hub lobby (${arenaName})`, async ({ browser, baseURL }) => {
  test.setTimeout(420000);
  // The test checks the match UI and rules. Keep the render target small for software WebGL.
  const contexts = await Promise.all([0, 1].map(() =>
    browser.newContext({ viewport: { width: 860, height: 640 }, deviceScaleFactor: 0.5 })));
  const [host, guest] = await Promise.all(contexts.map(context => context.newPage()));
  async function enter(page, name) {
    await page.goto(baseURL + '/game-hub/');
    await page.getByLabel('Display name').fill(name);
    await page.getByRole('button', { name: 'Continue', exact: true }).click();
    await page.getByRole('link', { name: 'Open Last Shell lobbies' }).click();
  }
  await enter(host, 'Shell host');
  await enter(guest, 'Shell guest');
  await host.getByRole('button', { name: 'Create code-only lobby' }).click();
  await expect(host.locator('#ls-invite')).toHaveText(/Room code: \w+/);
  const code = (await host.locator('#ls-invite').textContent()).replace('Room code: ', '');
  await guest.getByLabel('Room code').fill(code);
  await guest.getByRole('button', { name: 'Join with code' }).click();
  await host.getByLabel('Arena').selectOption(arena);
  await host.getByLabel('Match length').selectOption('1');
  await expect(guest.locator('#ls-settings-text')).toHaveText(`${arenaName} · 1 round`);
  await host.getByRole('button', { name: 'Start match' }).click();

  const frames = [host, guest].map(page => page.frameLocator('#ls-frame iframe'));
  // Whoever has the turn shoots the opponent until the single round ends.
  const until = Date.now() + 390000;
  while (Date.now() < until) {
    const over = await Promise.all(frames.map(frame => frame.getByText(/YOU SURVIVED|YOU LOST/).isVisible().catch(() => false)));
    if (over.every(Boolean)) break;
    let acted = false;
    for (const frame of frames) {
      const pick = frame.getByRole('button', { name: 'Pick up the shotgun' });
      if (await pick.isVisible().catch(() => false)) {
        await pick.click();
        await frame.getByRole('button', { name: 'Shoot opponent' }).click();
        acted = true;
        break;
      }
    }
    if (!acted) await host.waitForTimeout(1500);
  }
  await expect(frames[0].getByText(/YOU SURVIVED|YOU LOST/)).toBeVisible({ timeout: 20000 });
  await expect(frames[1].getByText(/YOU SURVIVED|YOU LOST/)).toBeVisible({ timeout: 20000 });
  const results = await Promise.all(frames.map(frame => frame.locator('.results h2').textContent()));
  expect(results.sort()).toEqual(['YOU LOST', 'YOU SURVIVED']);
  await expect(host.locator('#ls-status')).toHaveText(/You (won|lost) the match/);
  await Promise.all(contexts.map(context => context.close()));
});
