import { openEmbeddedRelay } from './embedded-relay.js';

const epoch = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;

async function memberKey(roomId, userId, uuidFormat) {
  const bytes = new TextEncoder().encode(roomId + ':' + userId);
  const hash = new Uint8Array(await crypto.subtle.digest('SHA-256', bytes));
  const hex = Array.from(hash, byte => byte.toString(16).padStart(2, '0')).join('');
  return uuidFormat
    ? [hex.slice(0, 8), hex.slice(8, 12), hex.slice(12, 16), hex.slice(16, 20), hex.slice(20, 32)].join('-')
    : hex.slice(0, 32);
}

export function connectEmbeddedMatch({ client, game, room, actor, port, showError, leaveMatch, relayReady }) {
  const propHunt = game.slug === 'prop-hunt';
  const host = room.host_id === actor;
  const peerField = propHunt ? 'peer' : 'from';
  const keys = new Map();
  const signals = new Map();
  const queued = new Map();
  let relay, activeMembers, roster;
  let closed = false;
  let signaling = false;
  let relayRequested = false;
  let nextPoll = 0;
  let fastPollUntil = Date.now() + 25000;

  function update(next) {
    room = next;
    activeMembers = new Set(room.members.map(member => member.user_id));
    if (!keys.size) return;
    const members = room.members.map(member => ({
      [propHunt ? 'id' : 'key']: keys.get(member.user_id), name: member.display_name,
    }));
    const current = JSON.stringify(members);
    if (roster !== current) {
      if (roster) port.postMessage({ type: 'roster', members });
      roster = current;
    }
    for (const id of signals.keys()) if (!activeMembers.has(id)) signals.delete(id);
    relay?.update(activeMembers);
  }

  function canSignal(id) {
    return id !== actor && activeMembers.has(id) && (host || id === room.host_id);
  }

  async function exchange() {
    if (closed || signaling) return;
    const entry = queued.entries().next().value;
    if (entry) queued.delete(entry[0]);
    let retry = false;
    signaling = true;
    try {
      const { data, error } = await client.rpc('embedded_game_signal', {
        p_lobby: room.id, p_peer: entry?.[0] ?? null, p_message: entry?.[1] ?? null,
      }).abortSignal(AbortSignal.timeout(8000));
      if (closed) return;
      if (error) throw error;
      for (const { sender, message } of data) {
        if (!canSignal(sender)) continue;
        const contents = JSON.stringify(message);
        if (signals.get(sender)?.contents === contents) continue;
        if (signals.get(sender)?.epoch !== message.from) fastPollUntil = Date.now() + 25000;
        signals.set(sender, { contents, epoch: message.from });
        port.postMessage({ type: 'signal', [peerField]: keys.get(sender), message });
      }
    } catch (error) {
      if (!closed) {
        showError(error);
        port.postMessage({ type: 'error' });
        // The latest setup is cumulative. Retry a transient failure on the next poll.
        if (entry && canSignal(entry[0]) && !queued.has(entry[0])
          && (!error.code || error.code === '57014' || error.name === 'AbortError')) {
          queued.set(...entry);
          retry = true;
        }
      }
    } finally {
      signaling = false;
      if (!closed && queued.size && !retry) void exchange();
    }
  }

  function sendSignal(data) {
    const message = data.message;
    if (!epoch.test(message?.from) || JSON.stringify(message).length > 24000) return;
    let target = room.host_id;
    if (propHunt) {
      target = [...keys].find(([, key]) => key === data.peer)?.[0];
    } else if (host) {
      target = [...signals].find(([, signal]) => signal.epoch === message.to)?.[0];
    }
    if (!canSignal(target)) return;
    queued.set(target, message);
    void exchange();
  }

  update(room);
  const launch = Promise.all(room.members.map(async member => [
    member.user_id, await memberKey(room.id, member.user_id, propHunt),
  ])).then(entries => {
    for (const [id, key] of entries) keys.set(id, key);
    update(room);
    const details = { host, self: keys.get(actor), members: JSON.parse(roster) };
    if (propHunt) details.hostId = keys.get(room.host_id);
    return details;
  });

  port.onmessage = ({ data }) => {
    if (closed) return;
    if (data?.type === 'signal') sendSignal(data);
    else if (data?.type === 'relay-start' && !relayRequested) {
      relayRequested = true;
      void relayReady.then(() => {
        if (closed) return;
        relay = openEmbeddedRelay({ client, game, room, actor, keys, port });
        relay.update(activeMembers);
      });
    } else if (data?.type === 'relay-packet') relay?.send(data.envelope);
    else if (data?.type === 'exit') void leaveMatch();
  };

  const timer = setInterval(() => {
    const now = Date.now();
    if (!roster || signaling || now < nextPoll) return;
    nextPoll = now + (now < fastPollUntil ? 750 : 2500);
    void exchange();
  }, 750);

  return {
    launch,
    update,
    close(message) {
      closed = true;
      clearInterval(timer);
      if (message) port.postMessage({ type: 'ended', message });
      port.close();
      return relay?.close();
    },
  };
}
