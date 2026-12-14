// Keep the authenticated Realtime connection in the Game Hub document. Same limits as the
// Counter-Attack Web relay: a 3-message burst and about 14 messages a second per sender.
// Lanes: the host publishes on `host`, which every guest reads; each guest publishes on its
// own `peer:<user>`, which only the host reads. Packets reach the game with the sender's
// member key (`keyOf`), never a user id.
export function openSniperDuelsRelay(client, room, actor, port, keyOf) {
  const base = 'sniper-duels:' + room.id + ':' + room.round + ':';
  const isHost = room.host_id === actor;
  const own = client.channel(base + (isHost ? 'host' : 'peer:' + actor), { config: { private: true } });
  const sources = isHost
    ? room.members.filter(member => member.user_id !== actor).map(member => ({ user: member.user_id, topic: base + 'peer:' + member.user_id }))
    : [{ user: room.host_id, topic: base + 'host' }];
  const reads = sources.map(source => ({ ...source, channel: client.channel(source.topic, { config: { private: true } }) }));
  const joined = new Set();
  let closed = false;
  let open = false;
  let tokens = 3;
  let refill = performance.now();
  // Sniper Duels packets carry their kind in `t`: snapshots from the host, commands from guests.
  const packetType = isHost ? 'snap' : 'cmd';

  for (const read of reads) {
    read.channel.on('broadcast', { event: 'match' }, ({ payload }) => {
      const from = keyOf(read.user);
      if (!closed && from && payload?.packet?.t === (isHost ? 'cmd' : 'snap')) {
        port.postMessage({ type: 'relay-packet', from, envelope: payload });
      }
    });
  }

  // Open once our own lane and at least one lane we read are joined (a guest who left
  // cannot be read any more, and must not hold the others up).
  const update = () => {
    const now = joined.has(own) && reads.some(read => joined.has(read.channel));
    if (now !== open) port.postMessage({ type: now ? 'relay-open' : 'relay-wait' });
    open = now;
  };
  for (const channel of [own, ...reads.map(read => read.channel)]) {
    channel.subscribe(status => {
      if (closed) return;
      if (status === 'SUBSCRIBED') joined.add(channel);
      else joined.delete(channel);
      update();
    });
  }

  return {
    send(envelope) {
      if (closed || !open || envelope?.packet?.t !== packetType
        || typeof envelope.epoch !== 'string' || envelope.epoch.length !== 36
        || JSON.stringify(envelope).length > 16000) return;
      const now = performance.now();
      tokens = Math.min(3, tokens + (now - refill) * 0.014);
      refill = now;
      if (tokens < 1) return;
      tokens -= 1;
      void own.send({ type: 'broadcast', event: 'match', payload: envelope });
    },
    close() {
      closed = true;
      void client.removeChannel(own);
      for (const read of reads) void client.removeChannel(read.channel);
    },
  };
}
