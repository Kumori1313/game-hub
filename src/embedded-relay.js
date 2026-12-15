const epoch = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

export function openEmbeddedRelay({ client, game, room, actor, keys, port }) {
  const host = room.host_id === actor;
  const propHunt = game.slug === 'prop-hunt';
  const lanes = new Map();
  const joined = new Set();
  const topic = game.slug + ':' + room.id + ':' + room.round + ':';
  let closed = false;
  let lastStatus;
  let tokens = 3;
  let refill = performance.now();

  function valid(envelope, fromHost) {
    const packet = envelope?.packet;
    if (!epoch.test(envelope?.epoch) || !packet || typeof packet !== 'object') return false;
    const expected = propHunt ? packet.k === (fromHost ? 'b' : 'm') : packet.t === (fromHost ? 'snap' : 'cmd');
    return expected && JSON.stringify(envelope).length <= 16000;
  }

  function reportStatus() {
    const peers = [...joined].filter(id => id !== actor).map(id => keys.get(id));
    const ready = joined.has(actor) && (propHunt ? peers.length > 0 : joined.size === lanes.size && peers.length > 0);
    const message = ready
      ? { type: 'relay-open', ...(propHunt && { peers }) }
      : { type: 'relay-wait' };
    const status = JSON.stringify(message);
    if (status !== lastStatus) port.postMessage(message);
    lastStatus = status;
  }

  function openLane(id) {
    const fromHost = id === room.host_id;
    const channel = client.channel(topic + (fromHost ? 'host' : 'peer:' + id), { config: { private: true } });
    lanes.set(id, channel);
    if (id !== actor) {
      channel.on('broadcast', { event: 'match' }, ({ payload }) => {
        if (!closed && lanes.get(id) === channel && joined.has(id) && valid(payload, fromHost)) {
          port.postMessage({ type: 'relay-packet', [propHunt ? 'peer' : 'from']: keys.get(id), envelope: payload });
        }
      });
    }
    channel.subscribe(status => {
      if (closed || lanes.get(id) !== channel) return;
      if (status === 'SUBSCRIBED') joined.add(id);
      else joined.delete(id);
      reportStatus();
    });
  }

  return {
    update(members) {
      if (closed) return;
      const wanted = host ? members : new Set([room.host_id, actor]);
      for (const [id, channel] of lanes) {
        if (wanted.has(id)) continue;
        lanes.delete(id);
        joined.delete(id);
        void client.removeChannel(channel);
      }
      for (const id of wanted) if (!lanes.has(id)) openLane(id);
      reportStatus();
    },
    send(envelope) {
      if (closed || !joined.has(actor) || !valid(envelope, host)) return;
      const now = performance.now();
      tokens = Math.min(3, tokens + (now - refill) * game.relayRate / 1000);
      refill = now;
      if (tokens < 1) return;
      tokens -= 1;
      void lanes.get(actor).send({ type: 'broadcast', event: 'match', payload: envelope });
    },
    close() {
      closed = true;
      return Promise.allSettled([...lanes.values()].map(channel => client.removeChannel(channel)));
    },
  };
}
