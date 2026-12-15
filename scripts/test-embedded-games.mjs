import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { createClient } from '@supabase/supabase-js';

const url = process.env.VITE_SUPABASE_URL;
const key = process.env.VITE_SUPABASE_PUBLISHABLE_KEY;
assert.ok(['127.0.0.1', 'localhost'].includes(new URL(url).hostname), 'Run against local Supabase only.');

for (const [game, capacity] of [['prop-hunt', 6], ['sniper-duels', 4]]) {
  const clients = [];
  let id;
  let host;
  const room = (guest, action, args = {}) => guest.client.rpc('room_action', {
    p_lobby: id, p_game: game, p_action: action, p_connection: guest.connection, ...args,
  });
  const signal = (guest, peer = null, message = null) => guest.client.rpc('embedded_game_signal', {
    p_lobby: id, p_peer: peer?.id, p_message: message,
  });
  async function guest(index) {
    const client = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
    clients.push(client);
    const { data, error } = await client.auth.signInAnonymously({ options: { data: { display_name: 'Test ' + index } } });
    assert.ifError(error);
    return { client, id: data.user.id, connection: randomUUID() };
  }
  async function subscribe(guest, lane) {
    const channel = guest.client.channel(`${game}:${id}:1:${lane}`, { config: { private: true } });
    const status = await new Promise(resolve => channel.on('broadcast', { event: 'match' }, () => {}).subscribe(resolve, 6000));
    return { channel, status };
  }

  try {
    const [creator, outsider, ...guests] = await Promise.all(Array.from({ length: capacity + 1 }, (_, index) => guest(index)));
    host = creator;
    const created = await room(host, 'create', { p_visibility: 'private' });
    assert.ifError(created.error);
    id = created.data;
    const waiting = await room(host, 'snapshot');
    assert.ifError(waiting.error);
    assert.equal(waiting.data.capacity, capacity);
    assert.equal(waiting.data.min_players, 2);
    assert.match((await room(host, 'start')).error?.message ?? '', /connected players/);
    assert.equal((await signal(host)).error?.code, '42501');
    assert.equal((await room(outsider, 'join')).error?.code, '42501');
    const code = waiting.data.join_code;
    for (const peer of guests) assert.ifError((await room(peer, 'join_code', { p_code: code })).error);
    assert.equal((await room(outsider, 'join_code', { p_code: code })).data?.code, 'ROOM_UNAVAILABLE');
    assert.equal((await room(guests[0], 'start')).error?.code, '42501');
    assert.ifError((await room(host, 'start')).error);

    const peers = guests.map(peer => ({ peer, ready: { kind: 'ready', from: randomUUID() } }));
    for (const { peer, ready } of peers) assert.ifError((await signal(peer, host, ready)).error);
    const inbox = await signal(host);
    assert.ifError(inbox.error);
    assert.equal(inbox.data.length, guests.length);
    const [first, second] = peers;
    assert.equal((await signal(first.peer, second.peer, first.ready)).error?.code, '42501');
    assert.equal((await signal(host, first.peer, first.ready)).error?.code, '22023');
    assert.equal((await signal(outsider)).error?.code, '42501');

    for (const { peer, ready } of [first, second]) {
      const offer = { kind: 'offer', from: randomUUID(), to: ready.from, sdp: 'test description' };
      assert.ifError((await signal(host, peer, offer)).error);
      assert.deepEqual((await signal(peer)).data, [{ sender: host.id, message: offer }]);
    }
    assert.deepEqual((await signal(first.peer)).data.map(entry => entry.message.to), [first.ready.from]);

    const peerLane = 'peer:' + first.peer.id;
    assert.equal((await subscribe(outsider, 'host')).status, 'CHANNEL_ERROR');
    assert.equal((await subscribe(second.peer, peerLane)).status, 'CHANNEL_ERROR');
    const hostReadsPeer = await subscribe(host, peerLane);
    const guestWritesPeer = await subscribe(first.peer, peerLane);
    assert.equal(hostReadsPeer.status, 'SUBSCRIBED');
    assert.equal(guestWritesPeer.status, 'SUBSCRIBED');
    await first.peer.client.removeChannel(guestWritesPeer.channel);
    assert.ifError((await room(first.peer, 'leave')).error);
    assert.equal((await signal(first.peer)).error?.code, '42501');
    assert.equal((await subscribe(first.peer, 'host')).status, 'CHANNEL_ERROR');
    assert.ok(!(await signal(host)).data.some(entry => entry.sender === first.peer.id));
    assert.equal((await room(host, 'snapshot')).data?.status, 'playing');

    for (const peer of guests.slice(1)) assert.ifError((await room(peer, 'leave')).error);
    assert.equal((await room(host, 'snapshot')).data?.status, game === 'prop-hunt' ? 'playing' : 'closed');
    assert.ifError((await room(host, 'leave')).error);
    assert.equal((await signal(host)).error?.code, '42501');
    console.log(`PASS ${game}: capacity, private admission, host-only start, paired signaling, relay lane isolation, and departure.`);
  } finally {
    if (id && host) await room(host, 'leave');
    await Promise.all(clients.map(async client => {
      await client.removeAllChannels();
      await client.auth.signOut();
    }));
  }
}
