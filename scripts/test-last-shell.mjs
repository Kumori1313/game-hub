import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createClient } from '@supabase/supabase-js';

// Last Shell rooms and server-owned rules against local Supabase. The catalog
// row ships with playable=false, so enable it locally first:
//   update public.game_catalog set playable=true where id='last-shell';
// Deterministic rule scenarios (every item, timeouts, best-of, randomness) also
// run against these same migrations in the game repository: npm run test:sql.
const url = process.env.VITE_SUPABASE_URL;
const key = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
assert.ok(['127.0.0.1', 'localhost'].includes(new URL(url).hostname), 'Run against local Supabase only.');
const clients = [];
let id;
async function guest(name) {
  const client = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
  clients.push(client);
  const { data, error } = await client.auth.signInAnonymously({ options: { data: { display_name: name } } });
  assert.ifError(error);
  return { client, connection: randomUUID(), id: data.user.id };
}
const room = (g, action, extra = {}) => g.client.rpc('room_action', {
  p_game: 'last-shell', p_action: action, p_lobby: id, p_connection: g.connection, ...extra,
});
const view = (g, since = 0) => g.client.rpc('shell_view', { p_lobby: id, p_since: since });
const act = (g, m, action, item = null, target = null) => g.client.rpc('shell_action', {
  p_lobby: id, p_match: m?.match_id ?? null, p_revision: m?.revision ?? null, p_action: action, p_item: item, p_target: target,
});
const noSecrets = data => {
  const text = JSON.stringify(data);
  assert.ok(!/"shells"|xray_seat|xray_live|seat_users/.test(text), 'A response exposed hidden match state.');
};

let host;
try {
  const players = await Promise.all(['LS host', 'LS peer', 'LS outsider'].map(guest));
  const [, peer, outsider] = players;
  host = players[0];
  const created = await room(host, 'create', { p_visibility: 'private', p_capacity: 2 });
  assert.ifError(created.error);
  id = created.data;
  const state = await room(host, 'snapshot');
  assert.ifError(state.error);
  assert.equal(state.data.last_shell.arena, 'random');
  assert.equal(state.data.last_shell.best_of, 3);
  assert.equal((await room(outsider, 'join')).error?.code, '42501');
  assert.ifError((await room(peer, 'join_code', { p_code: state.data.join_code })).error);

  // Host-only settings before start.
  assert.equal((await act(peer, null, 'configure', 'ship', '5')).error?.code, '42501');
  assert.equal((await act(host, null, 'configure', 'moon', '5')).error?.code, '22023');
  assert.ifError((await act(host, null, 'configure', 'saloon', '1')).error);
  assert.equal((await room(peer, 'snapshot')).data.last_shell.arena, 'saloon');
  assert.equal((await room(peer, 'start')).error?.code, '42501');
  assert.ifError((await room(host, 'start')).error);
  assert.equal((await act(host, null, 'configure', 'bunker', '3')).error?.code, '55000');

  // Each player sees only their own view; outsiders see nothing.
  assert.equal((await view(outsider)).error?.code, '42501');
  const first = await view(host);
  assert.ifError(first.error);
  noSecrets(first.data);
  const match = first.data.match;
  assert.equal(match.arena, 'saloon');
  assert.equal(match.best_of, 1);
  assert.deepEqual(match.health, [4, 4]);
  assert.deepEqual(match.events.map(e => e.kind), ['match', 'round', 'load']);
  assert.ok(match.shells_left >= 2 && match.shells_left <= 8);
  assert.ok(match.counts.live >= 1 && match.counts.blank >= 1);
  const mover = match.turn_seat === match.you ? host : peer;
  const waiter = mover === host ? peer : host;

  // Out-of-turn, stale and duplicate actions are refused without replay.
  assert.equal((await act(waiter, match, 'shoot', null, 'opponent')).error?.code, '55000');
  const shot = await act(mover, match, 'shoot', null, 'opponent');
  assert.ifError(shot.error);
  noSecrets(shot.data);
  assert.equal(shot.data.match.revision, match.revision + 1);
  const again = await act(mover, match, 'shoot', null, 'opponent');
  assert.ifError(again.error);
  assert.equal(again.data.stale, true);
  assert.equal(again.data.match.revision, match.revision + 1);
  const incremental = await view(waiter, match.last_seq);
  assert.ok(incremental.data.match.events.some(e => e.kind === 'shot'));

  // Leaving a running match forfeits it; the other player wins.
  assert.ifError((await room(mover, 'leave')).error);
  const after = await view(waiter);
  assert.equal(after.data.lobby_status, 'finished');
  assert.equal(after.data.match.forfeit, true);
  assert.equal(after.data.match.winner, after.data.match.you);
  assert.equal((await view(mover)).error?.code, '42501');
  console.log('PASS: code-only admission, host-only settings and start, private per-player views, turn order, stale refusal, and forfeit on leave.');
} finally {
  if (id && host) await room(host, 'leave');
  await Promise.all(clients.map(client => client.auth.signOut()));
}
