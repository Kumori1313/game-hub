import { openSniperDuelsRelay } from './sniper-duels-relay.js';

const gameId = 'sniper-duels';
const liveGame = 'https://vortezler.github.io/sniper-duels/';
const localGame = 'http://127.0.0.1:5179/sniper-duels/';

export function mountSniperDuelsRoom(container, client) {
  container.setAttribute('aria-labelledby', 'sd-title');
  container.innerHTML = `<h2 id="sd-title">Sniper Duels</h2>
    <p class="hint">A sniper free-for-all for 2–4 players. The room creator runs the match, picks the map and can add computer players.</p>
    <div id="sd-discovery">
      <div class="lobby-actions">
        <button class="button" type="button" id="sd-create">Create public lobby</button>
        <button class="secondary" type="button" id="sd-private">Create code-only lobby</button>
      </div>
      <label class="long-code-option"><input type="checkbox" id="sd-long-code" /> Use a 16-character code</label>
      <form class="code-entry" id="sd-code">
        <label for="sd-code-value">Room code</label>
        <div class="input-line">
          <input id="sd-code-value" autocomplete="off" maxlength="32" required />
          <button class="secondary" type="submit">Join with code</button>
        </div>
      </form>
      <ul class="lobby-list" id="sd-rooms"></ul>
    </div>
    <div id="sd-room" hidden>
      <p id="sd-members"></p>
      <p id="sd-invite" hidden></p>
      <div class="lobby-actions">
        <button class="button" type="button" id="sd-start" hidden>Start match</button>
        <button class="button" type="button" id="sd-launch" hidden>Open match</button>
        <button class="secondary" type="button" id="sd-leave">Leave lobby</button>
      </div>
    </div>
    <div class="cs-match-stage" id="sd-match-stage" hidden>
      <div class="cs-match-bar"><span>Sniper Duels</span>
        <button type="button" class="secondary" id="sd-match-leave">Leave match</button>
      </div>
      <div id="sd-frame"></div>
    </div>
    <p id="sd-status" role="status"></p>
    <p id="sd-error" class="error" role="alert"></p>
    <a href="/game-hub/" id="sd-back">Back to games</a>`;
  const node = id => container.querySelector('#' + id);
  const connection = crypto.randomUUID();
  const destination = new URL(location.hostname === '127.0.0.1' ? localGame : liveGame);
  let actor, room, frame, port, launchId, relay;
  let busy = false;
  let signaling = false;
  let queuedSignal;
  let fastPollUntil = 0;
  let nextPoll = 0;
  let syncing = false;
  let nextHeartbeat = 0;
  // Setup messages already passed on (the server returns the newest ones on every poll).
  let seenSignals = new Set();
  // Members' keys for the game: a hash of lobby and user, so the game never sees user ids.
  const keys = new Map();
  let rosterSent = '';

  async function memberKey(userId) {
    const id = room.id + ':' + userId;
    if (!keys.has(id)) {
      const digest = await crypto.subtle.digest('SHA-256', new TextEncoder().encode(id));
      keys.set(id, [...new Uint8Array(digest).slice(0, 8)].map(b => b.toString(16).padStart(2, '0')).join(''));
    }
    return keys.get(id);
  }
  const keyOf = userId => (room ? keys.get(room.id + ':' + userId) : undefined);

  /** The people in the match for the game: host first, then by seat. */
  async function gameMembers() {
    const ordered = [...room.members].sort((a, b) => (b.user_id === room.host_id) - (a.user_id === room.host_id) || a.seat - b.seat);
    return Promise.all(ordered.map(async member => ({ key: await memberKey(member.user_id), name: member.display_name })));
  }

  function closeBridge(message) {
    if (message && port) port.postMessage({ type: 'ended', message });
    port?.close();
    relay?.close();
    relay = null;
    port = null;
    queuedSignal = undefined;
    seenSignals = new Set();
    rosterSent = '';
    launchId = null;
  }

  function setRoom(next) {
    room = next;
    const url = new URL(location.href);
    if (next) url.searchParams.set('room', next.id);
    else url.searchParams.delete('room');
    if (url.href !== location.href) history.replaceState(null, '', url);
    if (!next || next.status === 'closed') closeBridge('The lobby has ended. Return to Game Hub.');
    else if (port && next.status === 'playing') void sendRoster();
    render();
  }

  /** Tells the game when someone has left the match (the member list only shrinks during play). */
  async function sendRoster() {
    const bound = port;
    const members = await gameMembers();
    const text = JSON.stringify(members);
    if (bound !== port || !port || text === rosterSent) return;
    if (rosterSent) port.postMessage({ type: 'roster', members });
    rosterSent = text;
  }

  function removeFrame() {
    closeBridge();
    frame?.remove();
    frame = null;
    node('sd-match-stage').hidden = true;
  }

  function render() {
    const active = room?.status === 'playing';
    node('sd-discovery').hidden = !!room;
    node('sd-room').hidden = !room;
    for (const button of container.querySelectorAll('button')) button.disabled = busy;
    node('sd-long-code').disabled = busy;
    node('sd-members').textContent = room ? room.members
      .map(member => member.display_name + (member.user_id === room.host_id ? ' (host)' : '')).join(' · ') : '';
    node('sd-invite').hidden = !room?.join_code;
    node('sd-invite').textContent = room?.join_code ? 'Room code: ' + room.join_code : '';
    node('sd-start').hidden = room?.status !== 'waiting' || room.host_id !== actor;
    node('sd-start').disabled = busy || !room?.playable || room.members.filter(member => member.connected).length < 2;
    node('sd-launch').hidden = !active;
    node('sd-match-leave').textContent = active ? 'Leave match' : 'Return to lobby';
    node('sd-status').textContent = room?.status === 'waiting' ? 'Waiting for the match to start.'
      : active ? 'Match started. Open the game.'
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
    const list = node('sd-rooms');
    const ids = new Set(data.map(lobby => lobby.id));
    for (const row of list.children) if (!ids.has(row.dataset.id)) row.remove();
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
    node('sd-error').textContent = error.message || 'Could not reach the lobby. Try again.';
  }

  async function perform(task) {
    if (!actor || busy) return;
    busy = true;
    node('sd-error').textContent = '';
    render();
    try { await task(); }
    catch (error) { showError(error); }
    finally {
      busy = false;
      render();
      if (!room) void sync();
    }
  }

  async function signal(message = null) {
    if (!port || !room || room.status !== 'playing') return;
    if (signaling) {
      if (message) queuedSignal = { message, port };
      return;
    }
    signaling = true;
    const recipient = port;
    try {
      const { data, error } = await client.rpc('sniper_duels_signal', { p_lobby: room.id, p_message: message })
        .abortSignal(AbortSignal.timeout(8000));
      if (recipient !== port) return;
      if (error) {
        showError(error);
        recipient.postMessage({ type: 'error', message: 'The lobby could not exchange connection details.' });
      } else if (Array.isArray(data)) {
        for (const item of data) {
          const text = JSON.stringify(item);
          const from = keyOf(item?.user);
          if (!from || seenSignals.has(text)) continue;
          seenSignals.add(text);
          recipient.postMessage({ type: 'signal', from, message: item.message });
        }
        if (seenSignals.size > 200) seenSignals = new Set([...seenSignals].slice(-100));
      }
    } finally {
      signaling = false;
      const queued = queuedSignal;
      queuedSignal = undefined;
      if (queued && queued.port === port) void signal(queued.message);
    }
  }

  window.addEventListener('message', async event => {
    if (!frame || event.origin !== destination.origin || event.source !== frame.contentWindow
      || event.data?.type !== 'sniper-duels-ready' || event.data.launch !== launchId || room?.status !== 'playing') return;
    const launch = launchId;
    const members = await gameMembers();
    const self = await memberKey(actor);
    if (launch !== launchId || !frame || room?.status !== 'playing') return;
    port?.close();
    relay?.close();
    relay = null;
    const channel = new MessageChannel();
    port = channel.port1;
    const boundPort = port;
    seenSignals = new Set();
    rosterSent = JSON.stringify(members);
    fastPollUntil = Date.now() + 25000;
    nextPoll = 0;
    boundPort.onmessage = ({ data }) => {
      if (boundPort !== port) return;
      if (data?.type === 'signal' && data.message && JSON.stringify(data.message).length <= 24000) void signal(data.message);
      else if (data?.type === 'relay-start' && !relay) relay = openSniperDuelsRelay(client, room, actor, boundPort, keyOf);
      else if (data?.type === 'relay-packet') relay?.send(data.envelope);
      else if (data?.type === 'exit') void leaveMatch();
    };
    frame.contentWindow.postMessage({
      type: 'sniper-duels-connect', launch: launchId, host: room.host_id === actor, self, members,
    }, destination.origin, [channel.port2]);
  });

  function create(visibility) {
    return perform(async () => {
      const options = { p_capacity: 4, p_visibility: visibility };
      if (visibility === 'private' && node('sd-long-code').checked) options.p_long_code = true;
      const id = await action('create', null, options);
      setRoom(await action('heartbeat', id));
    });
  }

  node('sd-create').onclick = () => create('public');
  node('sd-private').onclick = () => create('private');
  node('sd-code').onsubmit = event => {
    event.preventDefault();
    void perform(async () => setRoom(await action('join_code', null, { p_code: node('sd-code-value').value })));
  };
  node('sd-start').onclick = () => perform(async () => {
    await action('start');
    setRoom(await action('snapshot'));
  });
  node('sd-launch').onclick = () => {
    if (room?.status !== 'playing') return;
    removeFrame();
    launchId = crypto.randomUUID();
    const url = new URL(destination);
    url.hash = new URLSearchParams({ 'game-hub': launchId, parent: location.origin }).toString();
    frame = document.createElement('iframe');
    frame.title = 'Sniper Duels match';
    frame.setAttribute('sandbox', 'allow-scripts allow-same-origin allow-pointer-lock');
    // Full screen lets the game keep Ctrl+W and similar keys while playing.
    frame.allow = 'fullscreen';
    frame.src = url.href;
    node('sd-frame').append(frame);
    node('sd-match-stage').hidden = false;
  };
  function leaveMatch() {
    return perform(async () => {
      if (room && room.status !== 'closed') await action('leave');
      setRoom(null);
      removeFrame();
    });
  }
  node('sd-leave').onclick = leaveMatch;
  node('sd-match-leave').onclick = leaveMatch;
  node('sd-back').onclick = event => {
    if (!room) return;
    event.preventDefault();
    void perform(async () => {
      if (room.status !== 'closed') await action('leave');
      location.assign(node('sd-back').href);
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
