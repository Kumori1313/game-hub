// Last Shell lobby and match bridge. The hub owns identity, lobbies, codes,
// seats and Start; the rules run in SQL (shell_view / shell_action). The game
// runs in a frame on its own origin and receives only this player's view over
// a MessagePort bound to that origin, the frame and a launch id. No session
// token, room code or other player's secrets ever reach the frame.
const gameId = 'last-shell';
const arenas = [['random', 'Random'], ['bunker', 'Flooded Bunker'], ['casino', 'Abandoned Casino'], ['ship', 'Storm Cargo Ship'], ['saloon', 'Frontier Saloon']];
const lengths = [['1', '1 round'], ['3', 'Best of 3'], ['5', 'Best of 5']];

export function mountLastShellRoom(container, client, destination) {
  container.setAttribute('aria-labelledby', 'ls-title');
  const options = list => list.map(([value, label]) => `<option value="${value}">${label}</option>`).join('');
  container.innerHTML = `<h2 id="ls-title">Last Shell</h2>
    <p class="hint">A turn-based duel for two players. The server keeps the shell order hidden.</p>
    <div id="ls-discovery">
      <div class="lobby-actions">
        <button class="button" type="button" id="ls-create">Create public lobby</button>
        <button class="secondary" type="button" id="ls-private">Create code-only lobby</button>
        <button class="secondary" type="button" id="ls-practice">Practice vs bot</button>
      </div>
      <label class="long-code-option"><input type="checkbox" id="ls-long-code" /> Use a 16-character code</label>
      <form class="code-entry" id="ls-code">
        <label for="ls-code-value">Room code</label>
        <div class="input-line">
          <input id="ls-code-value" autocomplete="off" maxlength="32" required />
          <button class="secondary" type="submit">Join with code</button>
        </div>
      </form>
      <ul class="lobby-list" id="ls-rooms"></ul>
    </div>
    <div id="ls-room" hidden>
      <p id="ls-members"></p>
      <p id="ls-invite" hidden></p>
      <div id="ls-settings">
        <label for="ls-arena">Arena</label>
        <select id="ls-arena">${options(arenas)}</select>
        <label for="ls-length">Match length</label>
        <select id="ls-length">${options(lengths)}</select>
      </div>
      <p id="ls-settings-text"></p>
      <div class="lobby-actions">
        <button class="button" type="button" id="ls-start" hidden>Start match</button>
        <button class="button" type="button" id="ls-launch" hidden>Reopen match</button>
        <button class="secondary" type="button" id="ls-leave">Leave lobby</button>
      </div>
    </div>
    <div class="cs-match-stage" id="ls-match-stage" hidden>
      <div class="cs-match-bar"><span id="ls-stage-title">Last Shell</span>
        <button type="button" class="secondary" id="ls-match-leave">Leave match</button>
      </div>
      <div id="ls-frame"></div>
    </div>
    <p id="ls-status" role="status"></p>
    <p id="ls-error" class="error" role="alert"></p>
    <a href="/game-hub/" id="ls-back">Back to games</a>`;
  const node = id => container.querySelector('#' + id);
  node('ls-length').value = '3';
  const connection = crypto.randomUUID();
  let actor, room, frame, port, launchId, launchMode;
  let busy = false;
  let syncing = false;
  let nextHeartbeat = 0;
  let viewing = false;
  let nextView = 0;
  let since = 0;
  let matchId = null;
  let sentInitial = false;
  let viewTime = 0;
  let revision = 0;

  function arenaLabel(value) { return (arenas.find(([key]) => key === value) ?? arenas[0])[1]; }
  function lengthLabel(value) { return (lengths.find(([key]) => key === String(value)) ?? lengths[1])[1]; }

  function closeBridge(message) {
    if (message && port) port.postMessage({ type: 'ended', message });
    port?.close();
    port = null;
    launchId = null;
    since = 0;
    matchId = null;
    sentInitial = false;
    viewTime = 0;
    revision = 0;
  }

  function removeFrame() {
    closeBridge();
    frame?.remove();
    frame = null;
    node('ls-match-stage').hidden = true;
  }

  function setRoom(next) {
    const previous = room;
    room = next;
    const url = new URL(location.href);
    if (next) url.searchParams.set('room', next.id);
    else url.searchParams.delete('room');
    if (url.href !== location.href) history.replaceState(null, '', url);
    if (launchMode === 'match' && (!next || next.status === 'closed')) closeBridge(next?.reason || 'The lobby has ended.');
    // Open the match for both players as soon as it starts (and after a refresh).
    if (next?.status === 'playing' && previous?.status !== 'playing' && !(frame && launchMode === 'match')) launch('match');
    render();
  }

  function render() {
    const active = room?.status === 'playing' || room?.status === 'finished';
    const host = room?.host_id === actor;
    node('ls-discovery').hidden = !!room;
    node('ls-room').hidden = !room;
    for (const button of container.querySelectorAll('button')) button.disabled = busy;
    node('ls-long-code').disabled = busy;
    node('ls-members').textContent = room ? room.members
      .map(member => member.display_name + (member.user_id === room.host_id ? ' (host)' : '') + (member.connected ? '' : ' (away)')).join(' · ') : '';
    node('ls-invite').hidden = !room?.join_code;
    node('ls-invite').textContent = room?.join_code ? 'Room code: ' + room.join_code : '';
    const settings = room?.last_shell;
    const editable = room?.status === 'waiting' && host;
    node('ls-settings').hidden = !editable;
    node('ls-arena').disabled = !editable;
    node('ls-length').disabled = !editable;
    if (settings && !configuring && !desiredSettings) {
      node('ls-arena').value = settings.arena;
      node('ls-length').value = String(settings.best_of);
    }
    node('ls-settings-text').textContent = settings
      ? `${arenaLabel(settings.match?.arena ?? settings.arena)} · ${lengthLabel(settings.match?.best_of ?? settings.best_of)}` : '';
    node('ls-start').hidden = room?.status !== 'waiting' || !host;
    node('ls-start').disabled = busy || configuring || !room?.playable || room.members.filter(member => member.connected).length !== 2;
    node('ls-launch').hidden = !active || (frame && launchMode === 'match');
    node('ls-match-leave').textContent = launchMode === 'bot' ? 'Close practice' : room?.status === 'playing' ? 'Leave match' : 'Return to lobby';
    const match = settings?.match;
    node('ls-status').textContent = room?.status === 'waiting'
      ? (room.members.length < 2 ? 'Waiting for a second player.' : host ? 'Ready. Start the match.' : 'Waiting for the host to start.')
      : room?.status === 'playing' ? 'Match in progress.'
      : room?.status === 'finished' && match ? (match.winner === match.seat ? 'You won the match.' : 'You lost the match.') + (match.forfeit ? ' (forfeit)' : '')
      : room?.status === 'closed' ? room.reason || 'The lobby ended.' : '';
  }

  async function action(kind, id = room?.id ?? null, extra = {}) {
    const { data, error } = await client.rpc('room_action', {
      p_action: kind, p_lobby: id, p_connection: connection, p_game: gameId, ...extra,
    }).abortSignal(AbortSignal.timeout(10000));
    if (error || data?.error) throw error || { code: data.code, message: data.error };
    return data;
  }

  async function shell(name, args) {
    const { data, error } = await client.rpc(name, args).abortSignal(AbortSignal.timeout(10000));
    if (error) throw error;
    return data;
  }

  async function refreshRooms() {
    const { data, error } = await client.from('lobby_summaries').select('id,title,player_count,capacity')
      .eq('game_id', gameId).eq('status', 'waiting').order('created_at', { ascending: false }).limit(25)
      .abortSignal(AbortSignal.timeout(10000));
    if (error) throw error;
    if (room || !actor) return;
    const list = node('ls-rooms');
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
    node('ls-error').textContent = error.message || 'Could not reach the lobby. Try again.';
  }

  async function perform(task) {
    if (!actor || busy) return;
    busy = true;
    node('ls-error').textContent = '';
    render();
    try { await task(); }
    catch (error) { showError(error); }
    finally {
      busy = false;
      render();
      if (!room) void sync();
    }
  }

  /** Sends the caller's view to the frame. Only views for this lobby and caller. */
  function deliver(view, initial = false) {
    if (!port || !view) return;
    const nextMatch = view.match?.match_id ?? null;
    const changed = nextMatch !== matchId;
    // A poll can arrive after a newer action response. Keep the frame on the newer view.
    if (view.server_time < viewTime || (!changed && view.match?.revision < revision)) return;
    port.postMessage({ type: 'view', view, initial: initial || !sentInitial || changed });
    sentInitial = true;
    matchId = nextMatch;
    since = view.match?.last_seq ?? 0;
    viewTime = view.server_time;
    revision = view.match?.revision ?? 0;
  }

  async function pollView() {
    if (!port || launchMode !== 'match' || !room || viewing) return;
    viewing = true;
    const recipient = port;
    try {
      const view = await shell('shell_view', { p_lobby: room.id, p_since: sentInitial ? since : 0 });
      if (recipient === port) deliver(view);
    } catch (error) {
      if (recipient === port && (error.code === '42501' || error.code === 'P0002')) closeBridge('You are no longer in this lobby.');
      else showError(error);
    } finally {
      viewing = false;
    }
  }

  async function onPortMessage(data, boundPort) {
    if (boundPort !== port) return;
    if (data?.type === 'exit') {
      if (launchMode === 'bot') removeFrame();
      else void leaveMatch();
      render();
      return;
    }
    if (launchMode !== 'match' || typeof data?.id !== 'string' || data.id.length > 64) return;
    const reply = error => boundPort.postMessage({ type: 'result', id: data.id, error: error ? (error.message || 'The action failed.') : null });
    try {
      if (data.type === 'action' && ['use_item', 'shoot'].includes(data.action)) {
        const view = await shell('shell_action', {
          p_lobby: room.id, p_match: typeof data.match === 'string' ? data.match : null,
          p_revision: Number.isInteger(data.revision) ? data.revision : null, p_action: data.action,
          p_item: typeof data.item === 'string' ? data.item.slice(0, 16) : null,
          p_target: typeof data.target === 'string' ? data.target.slice(0, 16) : null, p_since: since,
        });
        if (boundPort === port) deliver(view);
        reply(view?.stale ? { message: 'The table changed before your move. Try again.' } : null);
      } else if (data.type === 'rematch' && room?.status === 'finished') {
        setRoom(await action('rematch', room.id, { p_round: room.round }));
        nextView = 0;
        reply(null);
      } else reply({ message: 'Unknown request.' });
    } catch (error) {
      reply(error);
    }
  }

  window.addEventListener('message', event => {
    if (!frame || event.origin !== destination.origin || event.source !== frame.contentWindow
      || event.data?.type !== 'last-shell-ready' || event.data.launch !== launchId) return;
    if (launchMode === 'match' && !(room?.status === 'playing' || room?.status === 'finished')) return;
    port?.close();
    const channel = new MessageChannel();
    port = channel.port1;
    const boundPort = port;
    since = 0;
    matchId = null;
    sentInitial = false;
    viewTime = 0;
    revision = 0;
    boundPort.onmessage = ({ data }) => void onPortMessage(data, boundPort);
    const settings = room?.last_shell;
    const name = room?.members.find(member => member.user_id === actor)?.display_name
      ?? document.querySelector('#guest-name')?.textContent ?? '';
    frame.contentWindow.postMessage({
      type: 'last-shell-connect', launch: launchId, mode: launchMode, name: name.slice(0, 24),
      arena: launchMode === 'bot' ? node('ls-arena').value : settings?.arena ?? 'random',
      best_of: Number(launchMode === 'bot' ? node('ls-length').value : settings?.best_of ?? 3),
    }, destination.origin, [channel.port2]);
    nextView = 0;
  });

  function launch(mode) {
    removeFrame();
    launchMode = mode;
    launchId = crypto.randomUUID();
    const url = new URL(destination);
    url.hash = new URLSearchParams({ 'game-hub': launchId, parent: location.origin }).toString();
    frame = document.createElement('iframe');
    frame.title = mode === 'bot' ? 'Last Shell practice' : 'Last Shell match';
    frame.setAttribute('sandbox', 'allow-scripts allow-same-origin');
    frame.setAttribute('allow', 'autoplay');
    frame.src = url.href;
    node('ls-stage-title').textContent = mode === 'bot' ? 'Last Shell · Practice vs bot' : 'Last Shell';
    node('ls-frame').append(frame);
    node('ls-match-stage').hidden = false;
    render();
  }

  function create(visibility) {
    return perform(async () => {
      const options = { p_capacity: 2, p_visibility: visibility };
      if (visibility === 'private' && node('ls-long-code').checked) options.p_long_code = true;
      const id = await action('create', null, options);
      setRoom(await action('heartbeat', id));
    });
  }

  // Settings changes are captured when made and sent in order, latest last.
  let desiredSettings = null;
  let configuring = false;
  function configure() {
    if (!room || room.status !== 'waiting' || room.host_id !== actor) return;
    desiredSettings = { arena: node('ls-arena').value, length: node('ls-length').value };
    if (!configuring) void sendSettings();
  }
  async function sendSettings() {
    configuring = true;
    render();
    const id = room.id;
    try {
      while (desiredSettings) {
        const wanted = desiredSettings;
        desiredSettings = null;
        await shell('shell_action', { p_lobby: id, p_match: null, p_revision: null, p_action: 'configure',
          p_item: wanted.arena, p_target: wanted.length });
        const next = await action('snapshot', id);
        if (room?.id === id && !desiredSettings) setRoom(next);
      }
    } catch (error) {
      showError(error);
    } finally {
      configuring = false;
      render();
    }
  }

  node('ls-create').onclick = () => create('public');
  node('ls-private').onclick = () => create('private');
  node('ls-practice').onclick = () => { if (actor) launch('bot'); };
  node('ls-arena').onchange = configure;
  node('ls-length').onchange = configure;
  node('ls-code').onsubmit = event => {
    event.preventDefault();
    void perform(async () => setRoom(await action('join_code', null, { p_code: node('ls-code-value').value })));
  };
  node('ls-start').onclick = () => perform(async () => {
    await action('start');
    setRoom(await action('snapshot'));
  });
  node('ls-launch').onclick = () => {
    if (room?.status === 'playing' || room?.status === 'finished') launch('match');
  };
  function leaveMatch() {
    return perform(async () => {
      removeFrame();
      if (room && room.status !== 'closed') await action('leave');
      setRoom(null);
    });
  }
  node('ls-leave').onclick = leaveMatch;
  node('ls-match-leave').onclick = () => {
    if (launchMode === 'bot' || room?.status !== 'playing') { removeFrame(); render(); }
    else void leaveMatch();
  };
  node('ls-back').onclick = event => {
    if (!room) return;
    event.preventDefault();
    void perform(async () => {
      if (room.status !== 'closed') await action('leave');
      location.assign(node('ls-back').href);
    });
  };

  document.addEventListener('guest-state', ({ detail }) => {
    if (!detail.ready || !detail.userId) {
      if (!detail.userId && actor) { actor = null; removeFrame(); setRoom(null); }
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
  // Poll the match once a second, every 4 s when the tab is hidden.
  setInterval(() => {
    const now = Date.now();
    if (!port || launchMode !== 'match' || now < nextView) return;
    nextView = now + (document.hidden ? 4000 : 1000);
    void pollView();
  }, 250);
}
