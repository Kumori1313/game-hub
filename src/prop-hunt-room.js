import { openPropHuntRelay } from './prop-hunt-relay.js';

const gameId = 'prop-hunt';
const liveGame = 'https://vortezler.github.io/prop-hunt/';
const localGame = 'http://127.0.0.1:5178/prop-hunt/';
const maxSignal = 24000;

export function mountPropHuntRoom(container, client) {
  container.setAttribute('aria-labelledby', 'ph-title');
  container.innerHTML = `<h2 id="ph-title">Prop Hunt</h2>
    <p class="hint">Two to six players. Hiders disguise as objects; the seeker has one gun and limited health. The room creator runs the match.</p>
    <div id="ph-discovery">
      <div class="lobby-actions">
        <button class="button" type="button" id="ph-create">Create public lobby</button>
        <button class="secondary" type="button" id="ph-private">Create code-only lobby</button>
      </div>
      <label class="long-code-option"><input type="checkbox" id="ph-long-code" /> Use a 16-character code</label>
      <form class="code-entry" id="ph-code">
        <label for="ph-code-value">Room code</label>
        <div class="input-line">
          <input id="ph-code-value" autocomplete="off" maxlength="32" required />
          <button class="secondary" type="submit">Join with code</button>
        </div>
      </form>
      <ul class="lobby-list" id="ph-rooms"></ul>
    </div>
    <div id="ph-room" hidden>
      <p id="ph-members"></p>
      <p id="ph-invite" hidden></p>
      <div class="lobby-actions">
        <button class="button" type="button" id="ph-start" hidden>Start match</button>
        <button class="button" type="button" id="ph-launch" hidden>Open match</button>
        <button class="secondary" type="button" id="ph-leave">Leave lobby</button>
      </div>
    </div>
    <div class="cs-match-stage" id="ph-match-stage" hidden>
      <div class="cs-match-bar"><span>Prop Hunt</span>
        <button type="button" class="secondary" id="ph-match-leave">Leave match</button>
      </div>
      <div id="ph-frame"></div>
    </div>
    <p id="ph-status" role="status"></p>
    <p id="ph-error" class="error" role="alert"></p>
    <a href="/game-hub/" id="ph-back">Back to games</a>`;
  const node = id => container.querySelector('#' + id);
  const connection = crypto.randomUUID();
  const destination = new URL(location.hostname === '127.0.0.1' ? localGame : liveGame);
  let actor, room, frame, port, launchId, relay;
  let busy = false;
  let signaling = false;
  let pendingSignals = new Map(); // peer user id -> latest setup message to send
  let lastSignals = new Map(); // sender user id -> last message passed to the game (JSON)
  let lastMembers = '';
  let fastPollUntil = 0;
  let nextPoll = 0;
  let syncing = false;
  let nextHeartbeat = 0;

  function closeBridge(message) {
    if (message && port) port.postMessage({ type: 'ended', message });
    port?.close();
    relay?.close();
    relay = null;
    port = null;
    pendingSignals = new Map();
    lastSignals = new Map();
    lastMembers = '';
    launchId = null;
  }

  function members() {
    return room ? room.members.map(member => ({ id: member.user_id, name: member.display_name })) : [];
  }

  function setRoom(next) {
    room = next;
    const url = new URL(location.href);
    if (next) url.searchParams.set('room', next.id);
    else url.searchParams.delete('room');
    if (url.href !== location.href) history.replaceState(null, '', url);
    if (!next || next.status === 'closed') closeBridge(next?.reason || 'The lobby has ended. Return to Game Hub.');
    else if (port) {
      // Tell the running game who is in the lobby; it drops links to members who left.
      const list = members();
      const current = JSON.stringify(list);
      if (current !== lastMembers) {
        lastMembers = current;
        port.postMessage({ type: 'roster', members: list });
        relay?.members(next.members);
      }
    }
    render();
  }

  function removeFrame() {
    closeBridge();
    frame?.remove();
    frame = null;
    node('ph-match-stage').hidden = true;
  }

  function render() {
    const active = room?.status === 'playing';
    const connected = room ? room.members.filter(member => member.connected).length : 0;
    node('ph-discovery').hidden = !!room;
    node('ph-room').hidden = !room;
    for (const button of container.querySelectorAll('button')) button.disabled = busy;
    node('ph-long-code').disabled = busy;
    node('ph-members').textContent = room ? room.members
      .map(member => member.display_name + (member.user_id === room.host_id ? ' (host)' : '')).join(' · ') : '';
    node('ph-invite').hidden = !room?.join_code;
    node('ph-invite').textContent = room?.join_code ? 'Room code: ' + room.join_code : '';
    node('ph-start').hidden = room?.status !== 'waiting' || room.host_id !== actor;
    node('ph-start').disabled = busy || !room?.playable || connected < 2;
    node('ph-launch').hidden = !active;
    node('ph-match-leave').textContent = active ? 'Leave match' : 'Return to lobby';
    node('ph-status').textContent = room?.status === 'waiting'
      ? (connected < 2 ? 'Waiting for at least one more player.' : 'Waiting for the host to start.')
      : active ? (room.host_id === actor
        ? 'Match started. Open the game and keep this tab visible: your browser runs the match.'
        : 'Match started. Open the game.')
      : room?.status === 'closed' ? room.reason || 'The lobby ended.' : '';
  }

  async function action(kind, id = room?.id ?? null, extra = {}) {
    const { data, error } = await client.rpc('room_action', {
      p_action: kind, p_lobby: id, p_connection: connection, p_game: gameId, ...extra,
    }).abortSignal(AbortSignal.timeout(10000));
    if (error || data?.error) throw error || { code: data.code, message: data.error };
    return data;
  }

  async function refreshRooms() {
    const { data, error } = await client.from('lobby_summaries').select('id,title,player_count,capacity')
      .eq('game_id', gameId).eq('status', 'waiting').order('created_at', { ascending: false }).limit(25)
      .abortSignal(AbortSignal.timeout(10000));
    if (error) throw error;
    if (room || !actor) return;
    const list = node('ph-rooms');
    const ids = new Set(data.map(lobby => lobby.id));
    for (const row of [...list.children]) if (!ids.has(row.dataset.id)) row.remove();
    for (const lobby of data) {
      let row = list.querySelector(`[data-id="${lobby.id}"]`);
      if (!row) {
        row = document.createElement('li');
        row.dataset.id = lobby.id;
        row.className = 'lobby-row';
        const label = document.createElement('span');
        const button = document.createElement('button');
        button.className = 'secondary';
        button.type = 'button';
        button.addEventListener('click', () => perform(async () => setRoom(await action('join', lobby.id))));
        row.append(label, button);
        list.append(row);
      }
      row.firstElementChild.textContent = `${lobby.title} · ${lobby.player_count}/${lobby.capacity}`;
      row.lastElementChild.disabled = lobby.player_count >= lobby.capacity;
      row.lastElementChild.textContent = row.lastElementChild.disabled ? 'Full' : 'Join';
    }
  }

  async function sync() {
    if (!actor || busy || syncing || !navigator.onLine) return;
    syncing = true;
    const id = room?.id;
    try {
      if (id && room.status !== 'closed') {
        const heartbeat = Date.now() >= nextHeartbeat;
        const current = await action(heartbeat ? 'heartbeat' : 'snapshot', id);
        if (room?.id === id && !busy) setRoom(current);
        if (heartbeat) nextHeartbeat = Date.now() + 12000;
      } else if (!id) await refreshRooms();
    } catch (error) {
      if (error.code === '42501' && room?.id === id) setRoom(null);
      showError(error);
    } finally {
      syncing = false;
    }
  }

  function showError(error) {
    if (error.code === 'PT401') document.dispatchEvent(new Event('guest-session-ended'));
    node('ph-error').textContent = error.message || 'Could not reach the lobby. Try again.';
  }

  async function perform(task) {
    if (!actor || busy) return;
    busy = true;
    node('ph-error').textContent = '';
    render();
    try { await task(); }
    catch (error) { showError(error); }
    finally {
      busy = false;
      render();
      if (!room) void sync();
    }
  }

  // One request at a time. Each call sends at most one queued message (the latest
  // for one peer) and always returns every message addressed to this player.
  async function signal() {
    if (!port || !room || room.status !== 'playing' || signaling) return;
    signaling = true;
    const recipient = port;
    const [peer, message] = pendingSignals.entries().next().value ?? [null, null];
    if (peer) pendingSignals.delete(peer);
    try {
      const { data, error } = await client.rpc('prop_hunt_signal', { p_lobby: room.id, p_peer: peer, p_message: message })
        .abortSignal(AbortSignal.timeout(8000));
      if (recipient !== port) return;
      if (error) {
        showError(error);
        recipient.postMessage({ type: 'error', message: 'The lobby could not exchange connection details.' });
      } else if (data && typeof data === 'object') {
        for (const [sender, value] of Object.entries(data)) {
          const current = JSON.stringify(value);
          if (lastSignals.get(sender) === current) continue;
          lastSignals.set(sender, current);
          recipient.postMessage({ type: 'signal', peer: sender, message: value });
        }
      }
    } finally {
      signaling = false;
      if (pendingSignals.size && recipient === port) void signal();
    }
  }

  window.addEventListener('message', event => {
    if (!frame || event.origin !== destination.origin || event.source !== frame.contentWindow
      || event.data?.type !== 'prop-hunt-ready' || event.data.launch !== launchId || room?.status !== 'playing') return;
    port?.close();
    relay?.close();
    relay = null;
    const channel = new MessageChannel();
    port = channel.port1;
    const boundPort = port;
    pendingSignals = new Map();
    lastSignals = new Map();
    lastMembers = JSON.stringify(members());
    fastPollUntil = Date.now() + 25000;
    nextPoll = 0;
    boundPort.onmessage = ({ data }) => {
      if (boundPort !== port) return;
      if (data?.type === 'signal' && typeof data.peer === 'string' && data.message
        && room.members.some(member => member.user_id === data.peer)
        && JSON.stringify(data.message).length <= maxSignal) {
        pendingSignals.set(data.peer, data.message);
        fastPollUntil = Date.now() + 25000;
        void signal();
      } else if (data?.type === 'relay-start' && !relay) relay = openPropHuntRelay(client, room, actor, boundPort);
      else if (data?.type === 'relay-packet') relay?.send(data.envelope);
      else if (data?.type === 'exit') void leaveMatch();
    };
    frame.contentWindow.postMessage({
      type: 'prop-hunt-connect', launch: launchId, host: room.host_id === actor,
      self: actor, hostId: room.host_id, members: members(),
    }, destination.origin, [channel.port2]);
  });

  function create(visibility) {
    return perform(async () => {
      const options = { p_capacity: 6, p_visibility: visibility };
      if (visibility === 'private' && node('ph-long-code').checked) options.p_long_code = true;
      const id = await action('create', null, options);
      setRoom(await action('heartbeat', id));
    });
  }

  node('ph-create').onclick = () => create('public');
  node('ph-private').onclick = () => create('private');
  node('ph-code').onsubmit = event => {
    event.preventDefault();
    void perform(async () => setRoom(await action('join_code', null, { p_code: node('ph-code-value').value })));
  };
  node('ph-start').onclick = () => perform(async () => {
    await action('start');
    setRoom(await action('snapshot'));
  });
  node('ph-launch').onclick = () => {
    if (room?.status !== 'playing') return;
    removeFrame();
    launchId = crypto.randomUUID();
    const url = new URL(destination);
    url.hash = new URLSearchParams({ 'game-hub': launchId, parent: location.origin }).toString();
    frame = document.createElement('iframe');
    frame.title = 'Prop Hunt match';
    frame.setAttribute('sandbox', 'allow-scripts allow-same-origin');
    frame.src = url.href;
    node('ph-frame').append(frame);
    node('ph-match-stage').hidden = false;
  };
  function leaveMatch() {
    return perform(async () => {
      if (room && room.status !== 'closed') await action('leave');
      setRoom(null);
      removeFrame();
    });
  }
  node('ph-leave').onclick = leaveMatch;
  node('ph-match-leave').onclick = leaveMatch;
  node('ph-back').onclick = event => {
    if (!room) return;
    event.preventDefault();
    void perform(async () => {
      if (room.status !== 'closed') await action('leave');
      location.assign(node('ph-back').href);
    });
  };

  document.addEventListener('guest-state', ({ detail }) => {
    if (!detail.ready || !detail.userId) {
      if (!detail.userId && actor) { actor = null; setRoom(null); }
      return;
    }
    if (actor === detail.userId) return;
    actor = detail.userId;
    void perform(async () => {
      const id = await action('current', null);
      if (id) setRoom(await action('heartbeat', id));
      else setRoom(null);
    });
  });
  setInterval(sync, 2500);
  setInterval(() => {
    const now = Date.now();
    if (signaling || !port || room?.status !== 'playing' || now < nextPoll) return;
    nextPoll = now + (now < fastPollUntil ? 750 : 2500);
    void signal();
  }, 750);
}
