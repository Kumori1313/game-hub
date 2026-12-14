// Keep the authenticated Realtime connection in the Game Hub document. Same limits as the
// Counter-Attack Web relay: one lane per side, 3-message burst, about 14 messages a second.
export function openSniperDuelsRelay(client, room, isHost, port) {
  const topic = 'sniper-duels:' + room.id + ':' + room.round + ':';
  const own = client.channel(topic + (isHost ? 'host' : 'peer'), { config: { private: true } });
  const other = client.channel(topic + (isHost ? 'peer' : 'host'), { config: { private: true } });
  const joined = new Set();
  let closed = false;
  let tokens = 3;
  let refill = performance.now();
  // Sniper Duels packets carry their kind in `t`: snapshots from the host, commands from the guest.
  const packetType = isHost ? 'snap' : 'cmd';

  other.on('broadcast', { event: 'match' }, ({ payload }) => {
    if (!closed && payload?.packet?.t === (isHost ? 'cmd' : 'snap')) {
      port.postMessage({ type: 'relay-packet', envelope: payload });
    }
  });

  for (const channel of [own, other]) {
    channel.subscribe(status => {
      if (closed) return;
      if (status === 'SUBSCRIBED') {
        joined.add(channel);
        if (joined.size === 2) port.postMessage({ type: 'relay-open' });
      } else {
        joined.delete(channel);
        port.postMessage({ type: 'relay-wait' });
      }
    });
  }

  return {
    send(envelope) {
      if (closed || joined.size !== 2 || envelope?.packet?.t !== packetType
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
      void client.removeChannel(other);
    },
  };
}
