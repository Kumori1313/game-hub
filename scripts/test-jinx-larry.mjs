import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createClient } from '@supabase/supabase-js';

// Don't Jinx Larry rooms and server-owned rules against local Supabase. The catalog
// row ships with playable=false, so enable it locally first:
//   update public.game_catalog set playable=true where id='jinx-larry';
// Deterministic rule scenarios (scoring, every tier, timers, departures, Mystery
// hiding, normalization) also run against these same migrations in the game
// repository: npm run test:sql.
const url = process.env.VITE_SUPABASE_URL;
const key = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
assert.ok(['127.0.0.1', 'localhost'].includes(new URL(url).hostname), 'Run against local Supabase only.');
const clients = [];
const lobbies = [];
async function guest(name) {
  const client = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
  clients.push(client);
  const { data, error } = await client.auth.signInAnonymously({ options: { data: { display_name: name } } });
  assert.ifError(error);
  return { client, connection: randomUUID(), id: data.user.id, name };
}
const room = (g, id, action, extra = {}) => g.client.rpc('room_action', {
  p_game: 'jinx-larry', p_action: action, p_lobby: id, p_connection: g.connection, ...extra,
});
const view = (g, id) => g.client.rpc('jinx_view', { p_lobby: id });
const act = (g, id, rev, action, payload = null) => g.client.rpc('jinx_action', { p_lobby: id, p_revision: rev, p_action: action, p_payload: payload });
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
const keysOf = (value, found = new Set()) => {
  if (Array.isArray(value)) value.forEach(item => keysOf(item, found));
  else if (value && typeof value === 'object') for (const [name, item] of Object.entries(value)) { found.add(name); keysOf(item, found); }
  return found;
};
// Fields that would reveal something a player may not know yet.
const noAnswers = data => {
  const found = keysOf(data);
  for (const name of ['answers', 'submissions', 'round_qs', 'used', 'user_id', 'winners_seats']) assert.ok(!found.has(name), `A response exposed ${name}.`);
};
async function lobby(host, names) {
  const created = await room(host, null, 'create', { p_visibility: 'private' });
  assert.ifError(created.error);
  const id = created.data;
  lobbies.push([host, id]);
  const state = await room(host, id, 'snapshot');
  assert.ifError(state.error);
  for (const peer of names) assert.ifError((await room(peer, id, 'join_code', { p_code: state.data.join_code })).error);
  return { id, state: state.data };
}
const validWords = data => data.match.question.valid.map(item => item.word);

try {
  const players = await Promise.all(['JL host', 'JL two', 'JL three', 'JL four', 'JL outsider'].map(guest));
  const [host, two, three, four, outsider] = players;
  const { id, state } = await lobby(host, [two]);

  // Admission, defaults and host-only settings before the match.
  assert.deepEqual(state.jinx_larry.settings, { rounds: 5, questions: 3, difficulty: 'ramp', seconds: 20, mode: 'standard' });
  assert.equal((await room(outsider, id, 'join')).error?.code, '42501');
  assert.equal((await act(two, id, null, 'configure', { rounds: 10 })).error?.code, '42501');
  assert.equal((await act(host, id, null, 'configure', { rounds: 7 })).error?.code, '22023');
  assert.equal((await act(host, id, null, 'configure', { cheat: 1 })).error?.code, '22023');
  assert.ifError((await act(host, id, null, 'configure', { rounds: 5, seconds: 10, mode: 'standard' })).error);
  assert.equal((await room(two, id, 'snapshot')).data.jinx_larry.settings.seconds, 10);
  assert.equal((await view(outsider, id)).error?.code, '42501');
  assert.equal((await room(host, id, 'start')).error?.message.includes('At least 3'), true, 'Two players must not be able to start.');

  assert.ifError((await room(three, id, 'join_code', { p_code: state.join_code })).error);
  assert.ifError((await room(four, id, 'join_code', { p_code: state.join_code })).error);
  assert.equal((await room(two, id, 'start')).error?.code, '42501');
  assert.ifError((await room(host, id, 'start')).error);
  assert.equal((await act(host, id, null, 'configure', { rounds: 10 })).error?.code, '55000');
  assert.equal((await room(host, id, 'rematch')).error !== null, true, 'A finished lobby never rematches.');

  // Every player gets their own view of the intro.
  const views = [];
  for (const g of [host, two, three, four]) {
    const first = await view(g, id);
    assert.ifError(first.error);
    noAnswers(first.data);
    assert.equal(first.data.match.phase, 'intro');
    assert.equal(first.data.match.question, null);
    views.push(first.data);
  }
  const larries = new Set(views.map(item => item.match.larry_seat));
  assert.equal(larries.size, 1, 'Standard mode shows everybody the same Larry.');
  assert.equal(views.filter(item => item.match.me.role === 'larry').length, 1);

  // The intro lasts a few seconds, then the question opens.
  let q;
  for (let i = 0; i < 40 && !q; i++) {
    await wait(500);
    const current = await view(host, id);
    if (current.data.match.phase === 'question') q = current.data;
  }
  assert.ok(q, 'The question never opened.');
  noAnswers(q);
  const words = validWords(q);
  assert.ok(words.length >= 2);

  // Invalid, stale and duplicate submissions are refused without locking.
  assert.equal((await act(two, id, q.match.rev, 'submit', { answer: 'zzyzx' })).error?.code, '22023');
  assert.equal((await act(two, id, q.match.rev, 'submit', { answer: 'two words' })).error?.code, '22023');
  assert.equal((await act(two, id, q.match.rev, 'submit', { answer: 7 })).error?.code, '22023');
  assert.equal((await act(outsider, id, q.match.rev, 'submit', { answer: words[0] })).error?.code, '42501');
  const stale = await act(two, id, q.match.rev - 1, 'submit', { answer: words[0] });
  assert.ifError(stale.error);
  assert.equal(stale.data.stale, true);
  assert.equal(stale.data.match.me.submitted, false);

  const first = await act(two, id, q.match.rev, 'submit', { answer: words[0].toUpperCase() + '!' });
  assert.ifError(first.error);
  assert.equal(first.data.match.me.answer.word, words[0]);
  assert.equal((await act(two, id, q.match.rev, 'submit', { answer: words[1] })).error?.code, '55000');
  // Others see only that this player has locked in, never the word.
  const peek = await view(three, id);
  noAnswers(peek.data);
  assert.equal(peek.data.match.players.find(item => item.name === 'JL two').submitted, true);
  assert.equal(peek.data.match.me.answer, null);
  assert.equal(JSON.stringify(peek.data.match.players).includes(words[0]), false);

  // Everyone locking in reveals at once.
  assert.ifError((await act(host, id, q.match.rev, 'submit', { answer: words[0] })).error);
  const almost = await act(three, id, q.match.rev, 'submit', { answer: words[1] });
  assert.ifError(almost.error);
  assert.equal(almost.data.match.phase, 'question');
  const done = await act(four, id, q.match.rev, 'submit', { answer: words[1] });
  assert.ifError(done.error);
  assert.equal(done.data.match.phase, 'reveal');
  assert.equal(done.data.match.reveal.groups.reduce((sum, group) => sum + group.count, 0), 4);
  assert.ok(done.data.match.reveal.deltas, 'Standard mode shows every player their points.');
  assert.equal((await act(two, id, q.match.rev, 'submit', { answer: words[1] })).data?.stale, true);

  // Larry leaving cancels the round; the others keep playing with a new Larry.
  const currentLarry = done.data.match.larry_seat;
  const leaver = [host, two, three, four].find((g, index) => views[index].match.you === currentLarry);
  const stayers = [host, two, three, four].filter(g => g !== leaver);
  assert.ifError((await room(leaver, id, 'leave')).error);
  assert.equal((await view(leaver, id)).error?.code, '42501');
  const restarted = await view(stayers[0], id);
  assert.equal(restarted.data.match.restarts, 1);
  assert.equal(restarted.data.match.phase, 'intro');
  assert.notEqual(restarted.data.match.larry_seat, currentLarry);
  assert.ok(restarted.data.match.scores.every(item => item.score === 0), 'A cancelled round awards no points.');

  // Dropping below three players ends the match; the leaver stays on the board.
  assert.ifError((await room(stayers[1], id, 'leave')).error);
  const over = await view(stayers[0], id);
  assert.equal(over.data.lobby_status, 'finished');
  assert.equal(over.data.match.phase, 'finished');
  assert.ok(over.data.match.final.winners.length >= 1);
  assert.equal(over.data.match.scores.length, 4);
  assert.equal(over.data.match.scores.filter(item => !item.active).length, 2);
  assert.equal(over.data.match.scores.filter(item => item.active).length, 2);
  const summary = await stayers[0].client.from('lobby_summaries').select('status').eq('id', id);
  assert.equal(summary.data?.[0]?.status ?? 'finished', 'finished');

  // Mystery mode: nobody but Larry learns who Larry is, and nobody sees other scores, before the round ends.
  const secret = await Promise.all(['JL m1', 'JL m2', 'JL m3', 'JL m4'].map(guest));
  const m = await lobby(secret[0], secret.slice(1));
  assert.ifError((await act(secret[0], m.id, null, 'configure', { mode: 'mystery', seconds: 10 })).error);
  assert.ifError((await room(secret[0], m.id, 'start')).error);
  const seen = await Promise.all(secret.map(async g => (await view(g, m.id)).data));
  const mystery = seen.filter(item => item.match.me.role === 'larry');
  assert.equal(mystery.length, 1);
  assert.equal(mystery[0].match.larry_seat, mystery[0].match.you);
  for (const item of seen.filter(item => item.match.me.role !== 'larry')) {
    assert.equal(item.match.larry_seat, null, 'Mystery mode must not reveal Larry\'s seat.');
    assert.equal(item.match.scores, null, 'Mystery mode hides scores until the round ends.');
    const found = keysOf(item);
    for (const name of ['larry_word', 'deltas', 'seats', 'as_larry']) assert.ok(!found.has(name), `Mystery view exposed ${name}.`);
  }
  console.log('PASS: admission, host-only settings and start, private per-player views, validation, stale and duplicate refusal, early reveal, Larry leaving, ending below three players, and Mystery hiding.');
} finally {
  for (const [g, id] of lobbies) await room(g, id, 'leave');
  await Promise.all(clients.map(client => client.auth.signOut()));
}
