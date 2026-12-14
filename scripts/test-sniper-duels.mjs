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
const userId = async g => (await g.client.auth.getUser()).data.user.id;
const subscribe = (g, topic) => new Promise(resolve => {
  g.client.channel(topic, { config: { private: true } }).on('broadcast', { event: 'match' }, () => {}).subscribe(resolve);
});
try {
  [host, ...guests] = await Promise.all([guest('SD host'), guest('SD peer'), guest('SD third'), guest('SD outsider')]);
  const [peer, third, outsider] = guests;
  const [hostUser, peerUser, thirdUser] = await Promise.all([host, peer, third].map(userId));
  const created = await room(host, 'create', { p_visibility: 'private', p_capacity: 4 });
  assert.ifError(created.error);
  id = created.data;
  assert.equal((await room(host, 'create', { p_visibility: 'private', p_capacity: 5 })).error?.code, '22023', 'At most four seats.');
  const state = await room(host, 'snapshot');
  assert.ifError(state.error);
  assert.equal((await signal(host)).error?.code, '42501');
  assert.equal((await room(outsider, 'join')).error?.code, '42501');
  assert.ifError((await room(peer, 'join_code', { p_code: state.data.join_code })).error);
  assert.ifError((await room(third, 'join_code', { p_code: state.data.join_code })).error);
  assert.equal((await room(peer, 'start')).error?.code, '42501');
  assert.equal(sql("select playable from public.game_catalog where id='sniper-duels'"), 'f', 'Sniper Duels must ship disabled.');
  assert.match((await room(host, 'start')).error?.message ?? '', /not enabled/);
  sql("update public.game_catalog set playable=true where id='sniper-duels'");
  enabled = true;
  assert.ifError((await room(host, 'start')).error);

  // Setup is kept per recipient: the host sees every guest's, each guest sees the host's.
  const [peerEpoch, thirdEpoch, hostA, hostB] = [randomUUID(), randomUUID(), randomUUID(), randomUUID()];
  assert.equal((await signal(outsider)).error?.code, '42501');
  assert.equal((await signal(peer, { kind: 'offer', from: peerEpoch, to: hostA, sdp: 'fixture' })).error?.code, '22023');
  const ready = { kind: 'ready', from: peerEpoch };
  const ready3 = { kind: 'ready', from: thirdEpoch };
  assert.deepEqual((await signal(peer, ready)).data, []);
  assert.deepEqual((await signal(third, ready3)).data, []);
  const offer = { kind: 'offer', from: hostA, to: peerEpoch, sdp: 'fixture offer' };
  const offer3 = { kind: 'offer', from: hostB, to: thirdEpoch, sdp: 'fixture offer 3' };
  assert.deepEqual((await signal(host, offer)).data, [{ user: peerUser, message: ready }, { user: thirdUser, message: ready3 }]);
  assert.ifError((await signal(host, offer3)).error);
  // Both offers survive (one row per recipient) and only the host's setup reaches a guest.
  const forThird = (await signal(third)).data;
  assert.deepEqual(forThird.map(x => x.message), [offer, offer3]);
  assert.ok(forThird.every(x => x.user === hostUser));
  const answer = { kind: 'answer', from: peerEpoch, to: hostA, sdp: 'fixture answer' };
  assert.ifError((await signal(peer, answer)).error);
  assert.ok((await signal(host)).data.some(x => x.user === peerUser && x.message.kind === 'answer'));
  const relay = { kind: 'relay', from: hostA, to: peerEpoch };
  const relayReady = { kind: 'relay-ready', from: peerEpoch, to: hostA };
  assert.equal((await signal(peer, relay)).error?.code, '22023');
  assert.equal((await signal(host, relayReady)).error?.code, '22023');
  assert.ifError((await signal(host, relay)).error);
  assert.ifError((await signal(peer, relayReady)).error);

  // Relay lanes: members read the host lane, a guest's lane is for that guest and the host.
  const lane = suffix => `sniper-duels:${id}:1:${suffix}`;
  assert.equal(await subscribe(outsider, lane('host')), 'CHANNEL_ERROR', 'Only room members can subscribe to the relay.');
  assert.equal(await subscribe(third, lane('host')), 'SUBSCRIBED');
  assert.equal(await subscribe(host, lane('peer:' + peerUser)), 'SUBSCRIBED');
  assert.equal(await subscribe(third, lane('peer:' + peerUser)), 'CHANNEL_ERROR', 'A guest cannot read another guest.');

  // A guest leaving a running three-player match gives up only their seat.
  assert.ifError((await room(third, 'leave')).error);
  assert.equal((await room(host, 'snapshot')).data.status, 'playing');
  assert.equal((await signal(third)).error?.code, '42501');
  // Down to two, a guest leaving ends it; here the host leaves instead.
  assert.ifError((await room(host, 'leave')).error);
  assert.equal((await signal(peer)).error?.code, '42501');
  console.log('PASS: ships disabled, 2–4 seats, code-only admission, host-only start, per-recipient role-bound signals, members-only relay with private guest lanes, a guest may leave a running match, and signaling revoked on close.');
} finally {
  if (id && host) await room(host, 'leave');
  if (enabled) sql("update public.game_catalog set playable=false where id='sniper-duels'");
  await Promise.all(clients.map(async client => {
    await client.removeAllChannels();
    await client.auth.signOut();
  }));
}
