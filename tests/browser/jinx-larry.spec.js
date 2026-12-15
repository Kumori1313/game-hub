import { expect, test } from '@playwright/test';

test.skip(process.env.TEST_JINX_LARRY !== 'true', "Requires Don't Jinx Larry on http://127.0.0.1:5181/jinx-larry/.");

// Guests meet in a hub lobby, the match opens in every frame, and they play to the
// results screen. Answers are picked from the frame's own suggestions.
const letters = 'etaoinshrdlucmfwypvbgkjqxz';

async function enter(page, name, baseURL) {
  await page.goto(baseURL + '/game-hub/');
  await page.getByLabel('Display name').fill(name);
  await page.getByRole('button', { name: 'Continue', exact: true }).click();
  await page.getByRole('link', { name: "Open Don't Jinx Larry lobbies" }).click();
}

async function answer(frame) {
  // Every call has a short timeout: a locator that waits for an element that is gone
  // (for example after the results appear) would otherwise block the whole test.
  const input = frame.locator('#answer');
  try {
    if (!(await input.count()) || !(await input.isEnabled({ timeout: 1000 }))) return false;
    for (const letter of letters) {
      await input.fill(letter, { timeout: 2000 });
      const chip = frame.locator('.suggestion:not(.did-you-mean)').first();
      if (await chip.count()) {
        const word = (await chip.textContent({ timeout: 1000 })) ?? '';
        await input.fill(word, { timeout: 2000 });
        await frame.locator('.answer-form .button').click({ timeout: 2000 });
        return true;
      }
    }
  } catch { /* the question moved on; try again on the next pass */ }
  return false;
}

async function lobby(browser, baseURL, count, settings) {
  const contexts = await Promise.all(Array.from({ length: count }, () => browser.newContext({ viewport: { width: 700, height: 900 } })));
  const pages = await Promise.all(contexts.map(context => context.newPage()));
  await Promise.all(pages.map((page, index) => enter(page, `JL ${index + 1}`, baseURL)));
  const [host, ...guests] = pages;
  await host.getByRole('button', { name: 'Create code-only lobby' }).click();
  await expect(host.locator('#jl-invite')).toHaveText(/Room code: \w+/);
  const code = (await host.locator('#jl-invite').textContent()).replace('Room code: ', '');
  for (const guest of guests) {
    await guest.getByLabel('Room code').fill(code);
    await guest.getByRole('button', { name: 'Join with code' }).click();
  }
  await host.locator('#jl-rounds').selectOption(String(settings.rounds));
  await host.locator('#jl-questions').selectOption(String(settings.questions));
  await host.locator('#jl-mode').selectOption(settings.mode);
  await host.locator('#jl-seconds').selectOption(String(settings.seconds));
  await expect(guests[0].locator('#jl-settings-text')).toContainText(settings.mode === 'mystery' ? 'Mystery' : 'Standard');
  await expect(host.locator('#jl-start')).toBeEnabled();
  return { contexts, pages, host, guests };
}

async function playToResults(pages, until) {
  const frames = pages.map(page => page.frameLocator('#jl-frame iframe'));
  while (Date.now() < until) {
    const done = await Promise.all(frames.map(frame => frame.locator('.results').isVisible().catch(() => false)));
    if (done.every(Boolean)) return frames;
    await Promise.all(frames.map(frame => answer(frame).catch(() => false)));
    await pages[0].waitForTimeout(700);
  }
  throw new Error('The match did not finish in time.');
}

for (const [name, count, mode] of [['Standard', 3, 'standard'], ['Mystery', 6, 'mystery']]) {
  test(`Don't Jinx Larry: ${count} players finish a ${name} match from a hub lobby`, async ({ browser, baseURL }) => {
    test.setTimeout(900000);
    const { contexts, pages, host } = await lobby(browser, baseURL, count, { rounds: 5, questions: 3, mode, seconds: 10 });
    await host.getByRole('button', { name: 'Start match' }).click();
    const frames = pages.map(page => page.frameLocator('#jl-frame iframe'));
    await Promise.all(frames.map(frame => expect(frame.locator('.intro')).toBeVisible({ timeout: 20000 })));

    const titles = await Promise.all(frames.map(frame => frame.locator('.intro .headline').textContent()));
    if (mode === 'mystery') {
      expect(titles.filter(title => title === 'You are Larry!')).toHaveLength(1);
      expect(titles.filter(title => title === 'Someone is Larry')).toHaveLength(count - 1);
    } else {
      expect(titles.filter(title => title === 'You are Larry!')).toHaveLength(1);
      expect(titles.filter(title => /is Larry$/.test(title))).toHaveLength(count - 1);
    }

    // Lock in an answer, refresh the hub page, and the frame comes back with the answer still locked.
    await Promise.all(frames.map(frame => expect(frame.locator('.question #answer')).toBeEnabled({ timeout: 20000 })));
    expect(await answer(frames[1])).toBe(true);
    await expect(frames[1].locator('.locked')).toContainText('Locked in');
    await pages[1].reload();
    await expect(pages[1].locator('#jl-frame iframe')).toBeVisible({ timeout: 30000 });
    await expect(pages[1].frameLocator('#jl-frame iframe').locator('.locked')).toContainText('Locked in', { timeout: 30000 });

    const finished = await playToResults(pages, Date.now() + 840000);
    for (const frame of finished) {
      await expect(frame.locator('.board-row')).toHaveCount(count);
      await expect(frame.locator('.headline')).toContainText(/wins!|tie!/);
    }
    await expect(host.locator('#jl-status')).toHaveText(/The match is over/);
    await Promise.all(contexts.map(context => context.close()));
  });
}
