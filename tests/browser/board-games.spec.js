import { expect, test } from '@playwright/test';

test.skip(process.env.TEST_BOARD_GAMES !== 'true', 'Requires Board Game Night on http://127.0.0.1:5182/board-games/.');

// Guests meet in a hub lobby, the match opens in each frame, and it is played to
// the end through the game's own interface.
const shots = process.env.BOARD_GAMES_SHOTS;
const contexts = [];
const errors = [];
test.afterEach(async () => {
  await Promise.all(contexts.splice(0).map(context => context.close()));
  expect(errors.splice(0)).toEqual([]);
});

async function guest(browser, baseURL, name, options = {}) {
  const context = await browser.newContext({ viewport: { width: 390, height: 844 }, ...options });
  contexts.push(context);
  const page = await context.newPage();
  page.on('pageerror', error => errors.push(error.message));
  page.on('console', message => {
    if (message.text().includes('Content Security Policy')) errors.push(message.text());
  });
  await page.goto(baseURL + '/game-hub/');
  await page.getByLabel('Display name').fill(name);
  await page.getByRole('button', { name: 'Continue', exact: true }).click();
  await page.getByRole('link', { name: 'Open Board Game Night lobbies' }).click();
  return { context, page, frame: page.frameLocator('#bg-frame iframe') };
}

async function lobby(host, others = [], seats = 2) {
  await host.page.getByLabel('Seats').selectOption(String(seats));
  await host.page.getByRole('button', { name: 'Create code-only lobby' }).click();
  // Visible as well as filled: a hidden line can still hold the last room's code.
  await expect(host.page.locator('#bg-invite')).toBeVisible();
  await expect(host.page.locator('#bg-invite')).toHaveText(/Room code: \w+/);
  const code = (await host.page.locator('#bg-invite').textContent()).replace('Room code: ', '');
  for (const other of others) {
    await other.page.getByLabel('Room code').fill(code);
    await other.page.getByRole('button', { name: 'Join with code' }).click();
    await expect(other.page.locator('#bg-members li').first()).toBeVisible();
  }
}

async function start(host, players, game) {
  await host.page.getByLabel('Game', { exact: true }).selectOption({ label: game });
  for (const player of players) await expect(player.page.locator('#bg-settings-text')).toContainText(game);
  await host.page.getByRole('button', { name: 'Start match' }).click();
  for (const player of players) await expect(player.frame.locator('.title')).toHaveText(game, { timeout: 20000 });
}

/** Clicks one of the matching elements, if any. */
async function any(locator) {
  const shown = locator.filter({ visible: true });
  const count = await shown.count();
  if (!count) return false;
  await shown.nth(Math.floor(Math.random() * count)).click({ timeout: 2000 });
  return true;
}

const movers = {
  'Drop Four': frame => any(frame.locator('.drop-columns button:not(:disabled)')),
  Checkers: async frame => (await any(frame.locator('.square.target'))) || any(frame.locator('.square.movable')),
  'Wild Cards': async frame => (await any(frame.locator('.color-picker .swatch')))
    || (await any(frame.locator('.hand-card:not(:disabled)')))
    || (await any(frame.locator('.deck:not(:disabled)')))
    || any(frame.getByRole('button', { name: 'Keep card' })),
  Ludo: async frame => {
    const token = frame.locator('.token.movable').first();
    if (await token.count()) {
      await token.dispatchEvent('click', undefined, { timeout: 2000 });
      return true;
    }
    return any(frame.getByRole('button', { name: 'Roll', disabled: false }));
  },
  'Fleet Command': async frame => {
    const ready = frame.getByRole('button', { name: 'Ready' });
    if (await ready.isVisible()) {
      await frame.getByRole('button', { name: 'Randomize' }).click();
      await ready.click({ timeout: 2000 });
      return true;
    }
    // Try beside a hit before searching open water, as a person would.
    const next = await frame.locator('.stage .board.sea').first().evaluate(board => {
      const open = [...board.querySelectorAll('.sea-cells button')].map(button => !button.disabled);
      const hits = [...board.querySelectorAll('.peg.struck')].map(peg => (peg.cy.baseVal.value - 5) + (peg.cx.baseVal.value - 5) / 10);
      const near = hits.flatMap(cell => [cell - 10, cell + 10, cell % 10 ? cell - 1 : -1, cell % 10 < 9 ? cell + 1 : -1]);
      const parity = open.map((free, cell) => (free && (Math.floor(cell / 10) + cell) % 2 === 0 ? cell : -1)).filter(cell => cell >= 0);
      const list = near.filter(cell => open[cell]);
      const pool = list.length ? list : parity.length ? parity : open.flatMap((free, cell) => (free ? [cell] : []));
      return pool.length ? pool[Math.floor(Math.random() * pool.length)] : null;
    });
    if (next === null) return false;
    await frame.locator('.stage .board.sea').first().locator('.sea-cells button').nth(next).click({ timeout: 2000 });
    return true;
  },
};

/** Whoever has the turn moves until the result shows. */
async function playOut(players, mover, limit = 600000, after = async () => {}) {
  const until = Date.now() + limit;
  let moves = 0;
  while (Date.now() < until) {
    if (await players[0].frame.locator('.result').isVisible()) break;
    let acted = false;
    for (const player of players) {
      if (await player.frame.locator('.status.mine').isVisible().catch(() => false)) {
        if (await mover(player.frame).catch(() => false)) {
          acted = true;
          await after(++moves);
        }
      }
    }
    await players[0].page.waitForTimeout(acted ? 60 : 250);
  }
  for (const player of players) await expect(player.frame.locator('.result')).toBeVisible({ timeout: 30000 });
  return Promise.all(players.map(player => player.frame.locator('.result h2').textContent()));
}

function expectOneOutcome(headings) {
  if (headings.includes('Draw')) expect(new Set(headings)).toEqual(new Set(['Draw']));
  else {
    expect(headings.filter(text => text === 'You win')).toHaveLength(1);
    expect(headings.filter(text => / wins$/.test(text))).toHaveLength(headings.length - 1);
  }
}

async function noOverflow(player) {
  expect(await player.frame.locator('body').evaluate(() => document.documentElement.scrollWidth <= innerWidth)).toBe(true);
}

async function shot(player, name) {
  if (shots) await player.page.screenshot({ path: `${shots}/${name}.png` });
}

const wide = { viewport: { width: 1280, height: 800 } };

for (const [game, slug] of [['Drop Four', 'drop-four'], ['Checkers', 'checkers'], ['Fleet Command', 'fleet-command'],
  ['Wild Cards', 'wild-cards'], ['Ludo', 'ludo']]) {
  test(`Board Game Night: two players finish ${game} from a hub lobby`, async ({ browser, baseURL }) => {
    test.setTimeout(720000);
    const host = await guest(browser, baseURL, 'Board host', wide);
    const peer = await guest(browser, baseURL, 'Board guest', { reducedMotion: 'reduce' });
    await lobby(host, [peer]);
    await start(host, [host, peer], game);
    const headings = await playOut([host, peer], movers[game], 660000, async moves => {
      if (moves === 14) {
        await shot(host, slug);
        await shot(peer, `${slug}-phone`);
        await noOverflow(peer);
      }
    });
    expectOneOutcome(headings);
    // The game's own rules must end it: a forfeit means a player never managed to move.
    for (const player of [host, peer]) await expect(player.frame.locator('.result p')).not.toContainText('ran out of time');
    await shot(host, `${slug}-result`);
    await expect(peer.page.locator('#bg-status')).toHaveText('Game over.');
  });
}

test('Board Game Night: two players finish Chess, agree a rematch and change game', async ({ browser, baseURL }) => {
  test.setTimeout(180000);
  const host = await guest(browser, baseURL, 'Board host', wide);
  const peer = await guest(browser, baseURL, 'Board guest');
  const players = [host, peer];
  await lobby(host, [peer]);
  await start(host, players, 'Chess');

  // The quickest mate: both sides only need their own two moves.
  async function foolsMate() {
    await expect.poll(async () => (await Promise.all(players.map(p => p.frame.locator('.status.mine').isVisible()))).filter(Boolean).length).toBe(1);
    const white = (await host.frame.locator('.status.mine').isVisible()) ? host : peer;
    const black = white === host ? peer : host;
    for (const [player, from, to] of [[white, 'f2', 'f3'], [black, 'e7', 'e5'], [white, 'g2', 'g4'], [black, 'd8', 'h4']]) {
      await expect(player.frame.locator('.status.mine')).toBeVisible();
      await player.frame.locator(`.square[aria-label^="${from} "]`).click();
      await player.frame.locator(`.square[aria-label^="${to} "]`).click();
    }
    await expect(black.frame.locator('.result h2')).toHaveText('You win');
    await expect(white.frame.locator('.result p')).toHaveText('Checkmate.');
    await expect(white.frame.locator('.move-list li')).toHaveCount(2);
    return white;
  }

  const first = await foolsMate();
  await shot(host, 'chess-result');
  await shot(peer, 'chess-phone');
  await noOverflow(peer);
  await host.frame.getByRole('button', { name: 'Play again' }).click();
  await expect(host.frame.getByRole('button', { name: /Waiting for Board guest/ })).toBeVisible();
  await peer.frame.getByRole('button', { name: 'Play again' }).click();
  for (const player of players) await expect(player.frame.locator('.result')).toBeHidden();
  // Colors swap on a rematch.
  expect(await foolsMate()).not.toBe(first);

  await expect(peer.frame.getByRole('button', { name: 'Change game' })).toHaveCount(0);
  await host.frame.getByRole('button', { name: 'Change game' }).click();
  for (const player of players) {
    await expect(player.page.locator('#bg-match-stage')).toBeHidden({ timeout: 10000 });
    await expect(player.page.locator('#bg-members li')).toHaveCount(2);
  }
  await start(host, players, 'Drop Four');
});

test('Board Game Night: bots fill empty seats, a refresh keeps the table and leaving forfeits', async ({ browser, baseURL }) => {
  test.setTimeout(600000);
  const host = await guest(browser, baseURL, 'Board host', wide);
  await lobby(host, [], 4);
  await host.page.getByLabel('Game', { exact: true }).selectOption({ label: 'Wild Cards' });
  await host.page.getByRole('button', { name: 'Add hard bot' }).click();
  await host.page.getByRole('button', { name: 'Add easy bot' }).click();
  await host.page.getByRole('button', { name: 'Add easy bot' }).click();
  await expect(host.page.locator('#bg-members li')).toHaveCount(4);
  await shot(host, 'lobby');
  await host.page.getByRole('button', { name: 'Start match' }).click();
  await expect(host.frame.locator('.title')).toHaveText('Wild Cards');
  let played = 0;
  await playOut([host], movers['Wild Cards'], 420000, async moves => {
    played = moves;
    if (moves === 4) await shot(host, 'wild-cards-bots');
  });
  // The person kept their seat to the end and did their own playing.
  expect(played).toBeGreaterThanOrEqual(4);
  await expect(host.frame.getByText(/you · left/)).toHaveCount(0);

  await host.frame.getByRole('button', { name: 'Change game' }).click();
  await expect(host.page.locator('#bg-match-stage')).toBeHidden({ timeout: 10000 });
  while (await host.page.getByRole('button', { name: /Remove bot/ }).count() > 1) {
    const before = await host.page.locator('#bg-members li').count();
    await host.page.getByRole('button', { name: /Remove bot/ }).first().click();
    await expect(host.page.locator('#bg-members li')).toHaveCount(before - 1);
  }
  await start(host, [host], 'Checkers');
  for (let moves = 0; moves < 3;) {
    if (await host.frame.locator('.status.mine').isVisible() && await movers.Checkers(host.frame).catch(() => false)) moves++;
    await host.page.waitForTimeout(400);
  }
  await expect(host.frame.locator('.status.mine')).toBeVisible({ timeout: 15000 });
  const board = () => host.frame.locator('.square').evaluateAll(squares => squares.map(square => square.getAttribute('aria-label')));
  const before = await board();
  await host.page.reload();
  await expect(host.frame.locator('.title')).toHaveText('Checkers', { timeout: 20000 });
  await expect.poll(board).toEqual(before);

  // A second person takes the bot's seat for a departure.
  await host.page.getByRole('button', { name: 'Leave match' }).click();
  await host.page.getByRole('button', { name: 'Press again to forfeit' }).click();
  await expect(host.page.getByRole('button', { name: 'Create code-only lobby' })).toBeVisible();
  const peer = await guest(browser, baseURL, 'Board guest');
  await lobby(host, [peer]);
  await start(host, [host, peer], 'Drop Four');
  await peer.page.getByRole('button', { name: 'Leave match' }).click();
  await peer.page.getByRole('button', { name: 'Press again to forfeit' }).click();
  await expect(host.frame.locator('.result h2')).toHaveText('You win', { timeout: 15000 });
  await expect(host.frame.getByRole('button', { name: 'Play again' })).toBeDisabled();
});
