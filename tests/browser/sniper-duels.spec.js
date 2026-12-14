import { expect, test } from '@playwright/test';

test.skip(process.env.TEST_SNIPER_DUELS !== 'true', 'Requires the Sniper Duels dev server on http://127.0.0.1:5179 and the game enabled in the catalog.');

for (const relay of [false, true]) {
  test(`Sniper Duels plays a round from a lobby over ${relay ? 'the fallback relay' : 'a direct connection'}`, async ({ browser, baseURL }) => {
    test.setTimeout(160000);
    const [hostContext, guestContext] = await Promise.all([
      browser.newContext({ viewport: { width: 900, height: 650 } }),
      browser.newContext({ viewport: { width: 900, height: 650 } }),
    ]);

    for (const context of [hostContext, guestContext]) {
      await context.addInitScript(forceRelay => {
        const observe = (packet, transport) => {
          if (packet?.t === 'snap') window.matchTransport = transport;
        };
        window.addEventListener('message', event => {
          if (event.data?.type !== 'sniper-duels-connect') return;
          event.ports[0].addEventListener('message', ({ data }) => {
            if (data?.type === 'relay-packet') observe(data.envelope.packet, 'relay');
          });
        });
        const Peer = window.RTCPeerConnection;
        window.RTCPeerConnection = class extends Peer {
          constructor(...args) {
            if (forceRelay) throw new Error('Direct transport disabled by the test');
            super(...args);
            this.addEventListener('datachannel', ({ channel }) => {
              channel.addEventListener('message', ({ data }) => observe(JSON.parse(data), 'direct'));
            });
          }
        };
      }, relay);
    }

    const host = await hostContext.newPage();
    const guest = await guestContext.newPage();
    async function enter(page, name) {
      await page.goto(baseURL + '/game-hub/');
      await page.getByLabel('Display name').fill(name);
      await page.getByRole('button', { name: 'Continue', exact: true }).click();
      await page.getByRole('link', { name: 'Open Sniper Duels lobbies' }).click();
      await expect(page.getByRole('button', { name: 'Create code-only lobby' })).toBeVisible();
    }
    async function openMatch(page) {
      await page.getByRole('button', { name: 'Open match', exact: true }).click();
      const iframe = await page.locator('#sd-frame iframe').elementHandle();
      return iframe.contentFrame();
    }

    try {
      await enter(host, 'Duel Host');
      await enter(guest, 'Duel Guest');
      await host.getByRole('button', { name: 'Create code-only lobby' }).click();
      const invite = host.locator('#sd-invite');
      await expect(invite).toHaveText(/^Room code: /);
      await guest.getByLabel('Room code').fill((await invite.textContent()).replace('Room code: ', ''));
      await guest.getByRole('button', { name: 'Join with code' }).click();
      await expect(host.getByRole('button', { name: 'Start match' })).toBeEnabled({ timeout: 15000 });
      await host.getByRole('button', { name: 'Start match' }).click();

      const [gameHost, gameGuest] = await Promise.all([openMatch(host), openMatch(guest)]);
      for (const [page, game] of [[host, gameHost], [guest, gameGuest]]) {
        await game.waitForURL(url => url.origin !== new URL(page.url()).origin);
        expect(await game.evaluate(() => localStorage.getItem('game-hub-auth'))).toBeNull();
      }
      // The host picks the map and starts; the guest waits for it.
      await expect(gameGuest.getByText(/Waiting for Duel Host/)).toBeVisible({ timeout: 45000 });
      await gameHost.getByRole('button', { name: 'Start match' }).click();
      for (const game of [gameHost, gameGuest]) await expect(game.getByText(/Round 1/)).toBeVisible({ timeout: 45000 });
      await expect.poll(() => gameGuest.evaluate(() => window.matchTransport)).toBe(relay ? 'relay' : 'direct');

      // A guest frame reload rejoins the running match.
      await gameGuest.evaluate(() => location.reload());
      await expect(gameGuest.getByText(/Round 1/)).toBeVisible({ timeout: 45000 });

      await host.getByRole('button', { name: 'Leave match', exact: true }).click();
      await expect(gameGuest.getByText(/lobby has ended/i)).toBeVisible({ timeout: 15000 });
      await guest.getByRole('button', { name: 'Return to lobby' }).click();
      await expect(guest.getByRole('button', { name: 'Create public lobby' })).toBeVisible();
    } finally {
      await Promise.all([hostContext.close(), guestContext.close()]);
    }
  });
}
