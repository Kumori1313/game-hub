import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { spawnSync } from 'node:child_process';
import { createClient } from '@supabase/supabase-js';

const url = process.env.VITE_SUPABASE_URL;
const key = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
assert.ok(['127.0.0.1', 'localhost'].includes(new URL(url).hostname), 'Run against local Supabase only.');
const clients = [];
// Sniper Duels ships with playable=false; the test enables it for its run and restores it.
function sql(query) {
  const r = spawnSync('sg', ['docker', '-c', 'docker exec -i supabase_db_game-hub psql -U postgres -d postgres -v ON_ERROR_STOP=1 -At'], { input: query, encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  return r.stdout.trim();
}
let id;
async function guest(name) {
  const client = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
  clients.push(client);
  const { error } = await client.auth.signInAnonymously({ options: { data: { display_name: name } } });
  assert.ifError(error);
  return { client, connection: randomUUID() };
}
const room = (g, action, extra = {}) => g.client.rpc('room_action', {
  p_game: 'sniper-duels', p_action: action, p_lobby: id, p_connection: g.connection, ...extra,
});
const signal = (g, message = null) => g.client.rpc('sniper_duels_signal', { p_lobby: id, p_message: message });
let host;
let guests;
let enabled = false;
try {
  [host, ...guests] = await Promise.all([guest('SD host'), guest('SD peer'), guest('SD outsider')]);
  const [peer, outsider] = guests;
  const created = await room(host, 'create', { p_visibility: 'private' });
  assert.ifError(created.error);
  id = created.data;
  const state = await room(host, 'snapshot');
  assert.ifError(state.error);
  assert.equal((await signal(host)).error?.code, '42501');
  assert.equal((await room(outsider, 'join')).error?.code, '42501');
  assert.ifError((await room(peer, 'join_code', { p_code: state.data.join_code })).error);
  assert.equal((await room(peer, 'start')).error?.code, '42501');
  assert.equal(sql("select playable from public.game_catalog where id='sniper-duels'"), 'f', 'Sniper Duels must ship disabled.');
  assert.match((await room(host, 'start')).error?.message ?? '', /not enabled/);
  sql("update public.game_catalog set playable=true where id='sniper-duels'");
  enabled = true;
  assert.ifError((await room(host, 'start')).error);

  const peerId = randomUUID();
  const hostId = randomUUID();
  assert.equal((await signal(outsider)).error?.code, '42501');
  assert.equal((await signal(peer, { kind: 'offer', from: peerId, to: hostId, sdp: 'fixture' })).error?.code, '22023');
  const ready = { kind: 'ready', from: peerId };
  const offer = { kind: 'offer', from: hostId, to: peerId, sdp: 'fixture offer' };
  const answer = { kind: 'answer', from: peerId, to: hostId, sdp: 'fixture answer' };
  assert.ifError((await signal(peer, ready)).error);
  assert.deepEqual((await signal(host, offer)).data, ready);
  assert.deepEqual((await signal(peer, answer)).data, offer);
  assert.deepEqual((await signal(host)).data, answer);
  const relay = { kind: 'relay', from: hostId, to: peerId };
  const relayReady = { kind: 'relay-ready', from: peerId, to: hostId };
  assert.equal((await signal(peer, relay)).error?.code, '22023');
  assert.equal((await signal(host, relayReady)).error?.code, '22023');
  assert.ifError((await signal(host, relay)).error);
  assert.deepEqual((await signal(peer, relayReady)).data, relay);
  assert.deepEqual((await signal(host)).data, relayReady);
  const channel = outsider.client.channel(`sniper-duels:${id}:1:host`, { config: { private: true } });
  const joined = await new Promise(resolve => {
    channel.on('broadcast', { event: 'match' }, () => {}).subscribe(resolve);
  });
  assert.equal(joined, 'CHANNEL_ERROR', 'Only room members can subscribe to the relay.');
  assert.ifError((await room(host, 'leave')).error);
  assert.equal((await signal(peer)).error?.code, '42501');
  console.log('PASS: ships disabled, code-only admission, host-only start, role-bound signal exchange, members-only relay, and signaling revoked on leave.');
} finally {
  if (id && host) await room(host, 'leave');
  if (enabled) sql("update public.game_catalog set playable=false where id='sniper-duels'");
  await Promise.all(clients.map(async client => {
    await client.removeAllChannels();
    await client.auth.signOut();
  }));
}
