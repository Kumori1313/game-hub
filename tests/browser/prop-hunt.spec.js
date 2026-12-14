import { expect, test } from '@playwright/test';

test.skip(process.env.TEST_PROP_HUNT !== 'true', 'Requires the Prop Hunt game on http://127.0.0.1:5178/prop-hunt/ and local Supabase.');

for (const relay of [false, true]) {
  test(`Prop Hunt: three players play ${relay ? 'over the Game Hub relay' : 'over direct connections'}`, async ({ browser, baseURL }) => {
    test.setTimeout(180000);
    const contexts = await Promise.all([0, 1, 2].map(() => browser.newContext({ viewport: { width: 1000, height: 700 } })));
    if (relay) {
      // Guests cannot open WebRTC, so the host moves them to the relay after 18 s.
      for (const context of contexts.slice(1)) {
        await context.addInitScript(() => {
          window.RTCPeerConnection = class { constructor() { throw new Error('Direct transport disabled by the test'); } };
        });
      }
    }
    const [host, one, two] = await Promise.all(contexts.map(context => context.newPage()));

    async function enter(page, name) {
      await page.goto(baseURL + '/game-hub/');
      await page.getByLabel('Display name').fill(name);
      await page.getByRole('button', { name: 'Continue', exact: true }).click();
      await page.getByRole('link', { name: 'Open Prop Hunt lobbies' }).click();
      await expect(page.getByRole('button', { name: 'Create code-only lobby' })).toBeVisible();
    }
    async function openMatch(page) {
      await page.getByRole('button', { name: 'Open match', exact: true }).click();
      const iframe = await page.locator('#ph-frame iframe').elementHandle();
      const game = await iframe.contentFrame();
      await game.waitForURL(url => url.origin !== new URL(page.url()).origin);
      await expect(game.locator('.panel.setup')).toBeVisible({ timeout: 30000 });
      return game;
    }
    const phase = game => game.evaluate(() => window.propHunt?.client?.phase);

    try {
      await enter(host, 'PH Host');
      await enter(one, 'PH One');
      await enter(two, 'PH Two');
      await host.getByRole('button', { name: 'Create code-only lobby' }).click();
      const invite = host.locator('#ph-invite');
      await expect(invite).toHaveText(/^Room code: /);
      const code = (await invite.textContent()).replace('Room code: ', '');
      for (const page of [one, two]) {
        await page.getByLabel('Room code').fill(code);
        await page.getByRole('button', { name: 'Join with code' }).click();
      }
      await expect(host.getByRole('button', { name: 'Start match' })).toBeEnabled({ timeout: 15000 });
      await host.getByRole('button', { name: 'Start match' }).click();

      const [gHost, gOne, gTwo] = await Promise.all([openMatch(host), openMatch(one), openMatch(two)]);
      for (const game of [gHost, gOne, gTwo]) {
        expect(await game.evaluate(() => localStorage.getItem('game-hub-auth'))).toBeNull();
      }
      await expect.poll(() => gHost.evaluate(() => window.propHunt.transport.roster.filter(r => r.connected).length),
        { timeout: relay ? 60000 : 30000 }).toBe(3);
      expect(await gOne.evaluate(() => window.propHunt.transport.isRelayed(0))).toBe(relay);

      await gHost.locator('#setup-start').click();
      for (const game of [gHost, gOne, gTwo]) await expect.poll(() => phase(game), { timeout: 20000 }).toBe('hiding');

      // A guest leaving frees its seat; the others keep playing.
      await two.getByRole('button', { name: 'Leave match', exact: true }).click();
      await expect.poll(() => gHost.evaluate(() => window.propHunt.host.state.players.find(p => p.seat === 3).connected),
        { timeout: 20000 }).toBe(false);
      expect(await phase(gOne)).toBe('hiding');

      // The host leaving ends the lobby for everyone.
      await host.getByRole('button', { name: 'Leave match', exact: true }).click();
      await expect(gOne.locator('.panel.message')).toContainText(/host left/i, { timeout: 20000 });
      await one.getByRole('button', { name: 'Return to lobby' }).click();
      await expect(one.getByRole('button', { name: 'Create public lobby' })).toBeVisible();
    } finally {
      await Promise.all(contexts.map(context => context.close()));
    }
  });
}
