import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createClient } from '@supabase/supabase-js';

// Board Game Night rooms and server-owned rules through the public API, against
// local Supabase with every migration applied. The deep rule checks (all six
// SQL engines against reference engines, timers, departures) live in the game
// repository: npm run test:sql.
const url = process.env.VITE_SUPABASE_URL;
const key = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
assert.ok(['127.0.0.1', 'localhost'].includes(new URL(url).hostname), 'Run against local Supabase only.');
const clients = [];

async function guest(name) {
  const client = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
  clients.push(client);
  const { data, error } = await client.auth.signInAnonymously({ options: { data: { display_name: name } } });
  assert.ifError(error);
  return { client, connection: randomUUID(), id: data.user.id };
}

let id;
const room = (g, action, extra = {}) => g.client.rpc('room_action', {
  p_game: 'board-games', p_action: action, p_lobby: id, p_connection: g.connection, ...extra,
});
async function ok(request) {
  const { data, error } = await request;
  assert.ifError(error);
  return data;
}
async function refused(request, code) {
  const { error } = await request;
  assert.ok(error, 'The request should have been refused.');
  if (code) assert.equal(error.code, code);
}
const view = (g, since = 0) => g.client.rpc('board_view', { p_lobby: id, p_since: since });
const move = (g, revision, action, payload = {}) => g.client.rpc('board_action', {
  p_lobby: id, p_revision: revision, p_action: action, p_payload: payload,
});

let host, peer;
try {
  [host, peer] = await Promise.all(['Board host', 'Board peer'].map(guest));
  const outsider = await guest('Board outsider');
  id = await ok(host.client.rpc('create_board_room', { p_capacity: 2, p_visibility: 'private', p_connection: host.connection }));
  let state = await ok(room(host, 'snapshot'));
  assert.equal(state.board.games.length, 6);
  assert.ok(state.board.games.every(game => game.playable));
  await ok(room(peer, 'join_code', { p_lobby: null, p_code: state.join_code }));
  await ok(room(peer, 'heartbeat'));

  await refused(peer.client.rpc('board_configure', { p_lobby: id, p_game: 'fleet' }), '42501');
  await refused(view(outsider), '42501');
  await refused(move(outsider, 1, 'drop', { col: 0 }), '42501');

  // Fleet Command keeps each fleet to its owner.
  await ok(host.client.rpc('board_configure', { p_lobby: id, p_game: 'fleet' }));
  await ok(room(host, 'start'));
  let mine = await ok(view(host));
  assert.equal(mine.state.phase, 'placing');
  const ships = ['carrier', 'battleship', 'cruiser', 'submarine', 'destroyer'].map((ship, row) => ({ id: ship, row, col: 0, dir: 'h' }));
  mine = await ok(move(host, mine.revision, 'place_fleet', { ships }));
  assert.equal(mine.state.ships.length, 5);
  const theirs = await ok(view(peer));
  assert.equal(theirs.state.ships, null);
  assert.ok(!JSON.stringify(theirs).includes('"cells"'), 'A response exposed the other fleet.');
  await ok(move(peer, theirs.revision, 'place_fleet', { ships }));

  mine = await ok(view(host));
  const [shooter, other] = mine.actors[0] === mine.you ? [host, peer] : [peer, host];
  const turn = await ok(view(shooter));
  await refused(move(other, turn.revision, 'fire', { cell: 0 }), '22023');
  const fired = await ok(move(shooter, turn.revision, 'fire', { cell: 0 }));
  assert.equal(fired.state.shots.length, 1);
  const replay = await ok(move(shooter, turn.revision, 'fire', { cell: 0 }));
  assert.equal(replay.stale, true, 'A repeated action must not be applied again.');
  assert.equal(replay.state.shots.length, 1);

  // Leaving mid-match gives the other player the win.
  await ok(room(peer, 'leave'));
  const done = await ok(view(host));
  assert.equal(done.phase, 'finished');
  assert.equal(done.winner, done.you);
  console.log('Board Game Night: rooms, secrecy, turn and replay checks passed.');
} finally {
  if (host && id) await room(host, 'leave');
  await Promise.all(clients.map(client => client.auth.signOut({ scope: 'local' })));
}
