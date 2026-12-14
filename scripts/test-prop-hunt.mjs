import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createClient } from '@supabase/supabase-js';

// Room rules and signaling for Prop Hunt against local Supabase. The catalog row
// ships with playable=false, so enable it locally first:
//   update public.game_catalog set playable=true where id='prop-hunt';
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
  p_game: 'prop-hunt', p_action: action, p_lobby: id, p_connection: g.connection, ...extra,
});
const signal = (g, peer = null, message = null) => g.client.rpc('prop_hunt_signal', { p_lobby: id, p_peer: peer?.id ?? peer, p_message: message });
async function subscribe(g, topic) {
  const channel = g.client.channel(topic, { config: { private: true } });
  const status = await new Promise(resolve => channel.on('broadcast', { event: 'match' }, () => {}).subscribe(resolve));
  await g.client.removeChannel(channel);
  return status;
}

let host;
try {
  const players = await Promise.all(['PH host', 'PH one', 'PH two', 'PH outsider'].map(guest));
  const [, one, two, outsider] = players;
  host = players[0];
  const created = await room(host, 'create', { p_visibility: 'private', p_capacity: 6 });
  assert.ifError(created.error);
  id = created.data;
  const state = await room(host, 'snapshot');
  assert.ifError(state.error);
  assert.equal((await room(host, 'start')).error?.message, 'At least two connected players are required.');
  assert.equal((await signal(host)).error?.code, '42501', 'No signaling before the match starts.');
  assert.equal((await room(outsider, 'join')).error?.code, '42501', 'Code-only lobby.');
  for (const g of [one, two]) assert.ifError((await room(g, 'join_code', { p_code: state.data.join_code })).error);
  assert.equal((await room(one, 'start')).error?.code, '42501', 'Only the host starts.');
  assert.ifError((await room(host, 'start')).error);
  assert.equal((await room(outsider, 'join_code', { p_code: state.data.join_code })).data?.code, 'ROOM_UNAVAILABLE', 'No joining a running match.');

  const e = { host: randomUUID(), one: randomUUID(), two: randomUUID() };
  const ready1 = { kind: 'ready', from: e.one };
  const ready2 = { kind: 'ready', from: e.two };
  assert.equal((await signal(outsider)).error?.code, '42501');
  assert.equal((await signal(one, two, ready1)).error?.code, '22023', 'Guests only talk to the host.');
  assert.equal((await signal(one, host, { kind: 'offer', from: e.one, to: e.host, sdp: 'x' })).error?.code, '22023');
  assert.equal((await signal(one, host, { kind: 'ready', from: e.one, pad: 'x'.repeat(25000) })).error?.code, '22023', 'Size cap.');
  assert.equal((await signal(host, outsider, { kind: 'offer', from: e.host, to: e.one, sdp: 'x' })).error?.code, '22023', 'Host addresses members only.');
  assert.equal((await signal(host, one, { kind: 'answer', from: e.host, to: e.one, sdp: 'x' })).error?.code, '22023');
  assert.ifError((await signal(one, host, ready1)).error);
  assert.ifError((await signal(two, host, ready2)).error);
  // The host reads every guest's message in one call.
  assert.deepEqual((await signal(host)).data, { [one.id]: ready1, [two.id]: ready2 });
  const offer1 = { kind: 'offer', from: e.host, to: e.one, sdp: 'offer one' };
  const offer2 = { kind: 'offer', from: e.host, to: e.two, sdp: 'offer two' };
  assert.ifError((await signal(host, one, offer1)).error);
  assert.ifError((await signal(host, two, offer2)).error);
  // Each guest sees only the host's message to itself.
  assert.deepEqual((await signal(one)).data, { [host.id]: offer1 });
  assert.deepEqual((await signal(two)).data, { [host.id]: offer2 });
  const answer1 = { kind: 'answer', from: e.one, to: e.host, sdp: 'answer one' };
  assert.deepEqual((await signal(one, host, answer1)).data, { [host.id]: offer1 });
  assert.deepEqual((await signal(host)).data, { [one.id]: answer1, [two.id]: ready2 });
  const relay = { kind: 'relay', from: e.host, to: e.two };
  const relayReady = { kind: 'relay-ready', from: e.two, to: e.host };
  assert.equal((await signal(two, host, relay)).error?.code, '22023');
  assert.equal((await signal(host, two, relayReady)).error?.code, '22023');
  assert.ifError((await signal(host, two, relay)).error);
  assert.deepEqual((await signal(two, host, relayReady)).data, { [host.id]: relay });

  // Relay lanes: members read the host lane; a guest lane is read by the host and that guest.
  const lobby = state.data;
  const lane = `prop-hunt:${id}:${lobby.round}:`;
  assert.equal(await subscribe(outsider, lane + 'host'), 'CHANNEL_ERROR', 'Only members read the host lane.');
  assert.equal(await subscribe(one, lane + 'host'), 'SUBSCRIBED');
  assert.equal(await subscribe(host, lane + 'peer:' + one.id), 'SUBSCRIBED');
  assert.equal(await subscribe(one, lane + 'peer:' + one.id), 'SUBSCRIBED');
  assert.equal(await subscribe(two, lane + 'peer:' + one.id), 'CHANNEL_ERROR', 'Guests cannot read each other.');

  // A guest leaving frees only that seat; its signaling slots go with it.
  assert.ifError((await room(two, 'leave')).error);
  const after = await room(host, 'snapshot');
  assert.ifError(after.error);
  assert.equal(after.data.status, 'playing');
  assert.equal(after.data.members.length, 2);
  assert.equal((await signal(two)).error?.code, '42501');
  assert.deepEqual((await signal(host)).data, { [one.id]: answer1 });

  // The host leaving closes the room for everyone.
  assert.ifError((await room(host, 'leave')).error);
  const closed = await room(one, 'snapshot');
  assert.equal(closed.data?.status, 'closed');
  assert.equal((await signal(one)).error?.code, '42501');
  id = null;
  console.log('PASS: 2-6 seats, host-only start with two connected, role-bound multi-peer signaling, lane access, guest leave frees a seat, host leave closes.');
} finally {
  if (id && host) await room(host, 'leave');
  await Promise.all(clients.map(async client => {
    await client.removeAllChannels();
    await client.auth.signOut();
  }));
}
