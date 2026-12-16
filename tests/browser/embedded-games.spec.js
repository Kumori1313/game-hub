import { expect, test } from '@playwright/test';

test.skip(process.env.TEST_EMBEDDED_GAMES !== 'true', 'Requires the two local game previews and enabled local catalog rows.');

const games = [
  { title: 'Prop Hunt', slug: 'prop-hunt', port: 5178, phase: /^(hiding|seeking)$/ },
  { title: 'Sniper Duels', slug: 'sniper-duels', port: 5179, phase: /^live$/ },
];

for (const game of games) {
  for (const relay of [false, true]) {
    test(`${game.title} starts and reconnects a guest over ${relay ? 'the relay' : 'WebRTC'}`, async ({ browser, baseURL }) => {
      test.setTimeout(150000);
      expect(new URL(baseURL).hostname).toBe('127.0.0.1');
      const contexts = await Promise.all(Array.from({ length: 3 }, () =>
        browser.newContext({ viewport: { width: 850, height: 650 } })));
      try {
        for (const context of contexts) {
          await context.addInitScript(({ slug, port, relay }) => {
            const prop = slug === 'prop-hunt';
            // Sniper Duels ticks in a worker. Skip its animation loop because
            // this test observes networking and the headless browser uses software WebGL.
            if (!prop && location.port === String(port)) window.requestAnimationFrame = () => 0;
            function observe(packet, transport) {
              const snap = prop ? (transport === 'relay' ? packet?.s : packet?.d) : packet;
              if (snap?.t === 'snap') {
                window.matchSnapshot = { transport, phase: prop ? snap.round.p : snap.r[0] };
              }
            }
            window.addEventListener('message', event => {
              if (event.data?.type !== slug + '-connect') return;
              window.gameLaunch = event.data;
              event.ports[0].addEventListener('message', ({ data }) => {
                if (data?.type === 'relay-packet') observe(data.envelope.packet, 'relay');
                if (data?.type === 'ended') window.matchEndMessage = data.message;
              });
            });
            const Peer = window.RTCPeerConnection;
            window.RTCPeerConnection = class extends Peer {
              constructor(...args) {
                super(...args);
                this.addEventListener('datachannel', ({ channel }) => {
                  channel.addEventListener('message', ({ data }) => observe(JSON.parse(data), 'direct'));
                });
              }

              addIceCandidate(candidate) {
                if (relay) return Promise.resolve();
                return super.addIceCandidate(candidate);
              }

              get localDescription() {
                const description = super.localDescription;
                if (!description || !relay) return description;
                return { type: description.type, sdp: description.sdp.replace(/^a=(?:candidate:|end-of-candidates).*\r?\n/gm, '') };
              }
            };
          }, { slug: game.slug, port: game.port, relay });
        }

        const pages = await Promise.all(contexts.map(context => context.newPage()));
        const [host, ...guests] = pages;
        const names = ['Test Host', 'First Guest', 'Second Guest'];
        await Promise.all(pages.map(async (page, index) => {
          await page.goto('/game-hub/');
          await page.getByLabel('Display name').fill(names[index]);
          await page.getByRole('button', { name: 'Continue', exact: true }).click();
          await page.getByRole('link', { name: 'Open ' + game.title + ' lobbies' }).click();
        }));
        await host.getByRole('button', { name: 'Create code-only lobby' }).click();
        const invite = host.locator('#cs-invite');
        await expect(invite).toHaveText(/^Room code: \w{4}$/);
        const code = (await invite.textContent()).split(' ').at(-1);
        for (const page of guests) {
          await page.getByLabel('Room code').fill(code);
          await page.getByRole('button', { name: 'Join with code' }).click();
        }
        await expect(host.locator('#cs-members')).toContainText(names[2]);
        await host.getByRole('button', { name: 'Start match' }).click();

        async function openGame(page) {
          await page.getByRole('button', { name: 'Open match' }).click();
          const frame = await (await page.locator('#cs-frame iframe').elementHandle()).contentFrame();
          await frame.waitForURL(url => url.port === String(game.port));
          await frame.waitForFunction(() => !!window.gameLaunch);
          return frame;
        }

        const [hostGame, ...guestGames] = await Promise.all(pages.map(openGame));
        if (game.slug === 'prop-hunt') {
          await expect(hostGame.locator('.roster')).toContainText(names[2]);
          await expect(hostGame.locator('.roster li:not(.away)')).toHaveCount(3, { timeout: 45000 });
        } else {
          await expect(hostGame.getByText('Players: ' + names.join(', '), { exact: true })).toBeVisible({ timeout: 45000 });
          for (const frame of guestGames) {
            await expect.poll(() => frame.evaluate(() => window.matchSnapshot?.phase), { timeout: 45000 }).toBe('setup');
          }
        }
        const launch = await guestGames[0].evaluate(() => ({
          keys: Object.keys(window.gameLaunch).sort(),
          auth: localStorage.getItem('game-hub-auth'),
          members: window.gameLaunch.members.map(member => Object.keys(member).sort()),
        }));
        expect(launch.keys).toEqual(game.slug === 'prop-hunt'
          ? ['host', 'hostId', 'launch', 'members', 'self', 'type']
          : ['host', 'launch', 'members', 'self', 'type']);
        expect(launch.auth).toBeNull();
        expect(launch.members).toEqual(names.map(() => game.slug === 'prop-hunt' ? ['id', 'name'] : ['key', 'name']));
        await hostGame.getByRole('button', { name: 'Start match' }).click();

        function receiving(frame) {
          return expect.poll(() => frame.evaluate(() => window.matchSnapshot), { timeout: 45000 })
            .toEqual({ transport: relay ? 'relay' : 'direct', phase: expect.stringMatching(game.phase) });
        }
        for (const frame of guestGames) await receiving(frame);
        const reloaded = guests[0].waitForEvent('framenavigated', { predicate: frame => frame === guestGames[0] });
        await guestGames[0].evaluate(() => { setTimeout(() => location.reload(), 0); });
        await reloaded;
        await guestGames[0].waitForLoadState('domcontentloaded');
        await receiving(guestGames[0]);
        await guests[1].getByRole('button', { name: 'Leave match', exact: true }).click({ timeout: 10000 });
        await expect(host.locator('#cs-members')).not.toContainText(names[2]);
        // Starting Sniper Duels can enter fullscreen. Release it before using the hub bar.
        await hostGame.evaluate(async () => {
          if (document.pointerLockElement) document.exitPointerLock();
          if (document.fullscreenElement) await document.exitFullscreen();
        });
        await host.getByRole('button', { name: 'Leave match', exact: true }).click({ timeout: 10000 });
        await expect(guests[0].getByRole('button', { name: 'Return to lobby' })).toBeVisible();
        if (game.slug === 'prop-hunt') {
          await expect.poll(() => guestGames[0].evaluate(() => window.matchEndMessage)).toBe('The host left.');
        }
      } finally {
        await Promise.all(contexts.map(context => context.close()));
      }
    });
  }
}
