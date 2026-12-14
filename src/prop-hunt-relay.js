// Prop Hunt relay lanes on Supabase Realtime, kept in the Game Hub document so
// the game frame never holds the hub session. The host publishes one shared
// lane and reads one lane per guest; a guest publishes its own lane and reads
// the host's. Lanes open only when the game asks (a guest's WebRTC link failed).
const maxPacket = 16000;

export function openPropHuntRelay(client, room, actor, port) {
  const isHost = room.host_id === actor;
  const prefix = 'prop-hunt:' + room.id + ':' + room.round + ':';
  const own = client.channel(prefix + (isHost ? 'host' : 'peer:' + actor), { config: { private: true } });
  const reads = new Map(); // user id -> channel
  const joined = new Set();
  let closed = false;
  // Tokens per ms. The game sends 5 host packets/s and guest input at most 5/s plus actions.
  // Worst case with five relayed guests stays near the Free plan's 100 messages/s
  // (each broadcast counts once plus once per recipient).
  const rate = 0.007;
  let tokens = 3;
  let refill = performance.now();

  function report() {
    if (closed) return;
    if (!joined.has(own)) { port.postMessage({ type: 'relay-wait' }); return; }
    const peers = [...reads].filter(([, channel]) => joined.has(channel)).map(([id]) => id);
    port.postMessage(peers.length ? { type: 'relay-open', peers } : { type: 'relay-wait' });
  }

  function watch(channel) {
    channel.subscribe(status => {
      if (closed) return;
      if (status === 'SUBSCRIBED') joined.add(channel);
      else joined.delete(channel);
      report();
    });
  }

  function read(id) {
    if (reads.has(id)) return;
    const channel = client.channel(prefix + (isHost ? 'peer:' + id : 'host'), { config: { private: true } });
    channel.on('broadcast', { event: 'match' }, ({ payload }) => {
      if (!closed && payload && typeof payload.epoch === 'string' && payload.epoch.length === 36) {
        port.postMessage({ type: 'relay-packet', peer: id, envelope: payload });
      }
    });
    reads.set(id, channel);
    watch(channel);
  }

  watch(own);
  if (isHost) for (const member of room.members) { if (member.user_id !== actor) read(member.user_id); }
  else read(room.host_id);

  return {
    /** Host: follow guests joining and leaving the lobby. */
    members(list) {
      if (closed || !isHost) return;
      const ids = new Set(list.filter(m => m.user_id !== actor).map(m => m.user_id));
      for (const id of ids) read(id);
      for (const [id, channel] of reads) {
        if (ids.has(id)) continue;
        reads.delete(id);
        joined.delete(channel);
        void client.removeChannel(channel);
      }
      report();
    },
    send(envelope) {
      if (closed || !joined.has(own) || typeof envelope?.epoch !== 'string' || envelope.epoch.length !== 36
        || JSON.stringify(envelope).length > maxPacket) return;
      const now = performance.now();
      tokens = Math.min(3, tokens + (now - refill) * rate);
      refill = now;
      if (tokens < 1) return;
      tokens -= 1;
      void own.send({ type: 'broadcast', event: 'match', payload: envelope });
    },
    close() {
      closed = true;
      void client.removeChannel(own);
      for (const channel of reads.values()) void client.removeChannel(channel);
    },
  };
}
