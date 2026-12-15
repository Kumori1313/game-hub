// Don't Jinx Larry lobby and match bridge. The hub owns identity, lobbies, codes,
// seats and Start; the rules run in SQL (jinx_view / jinx_action). The game runs in
// a frame on its own origin and receives only this player's view over a
// MessagePort bound to that origin, the frame and a launch id. No session token,
// room code or other player's secrets ever reach the frame.
const gameId = 'jinx-larry';
const minPlayers = 3;
const choices = {
  rounds: [[5, '5 rounds'], [10, '10 rounds'], [15, '15 rounds']],
  questions: [[3, '3 questions'], [4, '4 questions'], [5, '5 questions']],
  difficulty: [['ramp', 'Ramp (easy to hard)'], ['easy', 'Easy'], ['medium', 'Medium'], ['hard', 'Hard'], ['coin', 'Coin flip'], ['chaos', 'Chaos']],
  seconds: [[10, '10 seconds'], [20, '20 seconds'], [30, '30 seconds']],
  mode: [['standard', 'Standard (Larry is known)'], ['mystery', 'Mystery (Larry is secret)']],
};
const defaults = { rounds: 5, questions: 3, difficulty: 'ramp', seconds: 20, mode: 'standard' };

export function mountJinxLarryRoom(container, client, destination) {
  container.setAttribute('aria-labelledby', 'jl-title');
  const options = list => list.map(([value, label]) => `<option value="${value}">${label}</option>`).join('');
  const select = (key, label) => `<label for="jl-${key}">${label}</label><select id="jl-${key}">${options(choices[key])}</select>`;
  container.innerHTML = `<h2 id="jl-title">Don't Jinx Larry</h2>
    <p class="hint">A word-matching party game for three to six players. Larry wants you to say his word. Everyone else wants to say something different.</p>
    <div id="jl-discovery">
      <div class="lobby-actions">
        <button class="button" type="button" id="jl-create">Create public lobby</button>
        <button class="secondary" type="button" id="jl-private">Create code-only lobby</button>
      </div>
      <label class="long-code-option"><input type="checkbox" id="jl-long-code" /> Use a 16-character code</label>
      <form class="code-entry" id="jl-code">
        <label for="jl-code-value">Room code</label>
        <div class="input-line">
          <input id="jl-code-value" autocomplete="off" maxlength="32" required />
          <button class="secondary" type="submit">Join with code</button>
        </div>
      </form>
      <ul class="lobby-list" id="jl-rooms"></ul>
    </div>
    <div id="jl-room" hidden>
      <p id="jl-members"></p>
      <p id="jl-invite" hidden></p>
      <div id="jl-settings">
        ${select('rounds', 'Rounds')}
        ${select('questions', 'Questions per round')}
        ${select('difficulty', 'Difficulty')}
        ${select('seconds', 'Time per question')}
        ${select('mode', 'Mode')}
      </div>
      <p id="jl-settings-text"></p>
      <div class="lobby-actions">
        <button class="button" type="button" id="jl-start" hidden>Start match</button>
        <button class="button" type="button" id="jl-launch" hidden>Reopen match</button>
        <button class="secondary" type="button" id="jl-leave">Leave lobby</button>
      </div>
    </div>
    <div class="cs-match-stage" id="jl-match-stage" hidden>
      <div class="cs-match-bar"><span id="jl-stage-title">Don't Jinx Larry</span>
        <button type="button" class="secondary" id="jl-match-leave">Leave match</button>
      </div>
      <div id="jl-frame"></div>
    </div>
    <p id="jl-status" role="status"></p>
    <p id="jl-error" class="error" role="alert"></p>
    <a href="/game-hub/" id="jl-back">Back to games</a>`;
  const node = id => container.querySelector('#' + id);
  const settingKeys = Object.keys(defaults);
  for (const key of settingKeys) node('jl-' + key).value = String(defaults[key]);
  const connection = crypto.randomUUID();
  let actor, room, frame, port, launchId;
  let busy = false;
  let syncing = false;
  let nextHeartbeat = 0;
  let viewing = false;
  let nextView = 0;
  let sentInitial = false;
  let viewTime = 0;
  let revision = -1;
  let matchId = null;

  function label(key, value) {
    return (choices[key].find(([item]) => String(item) === String(value)) ?? choices[key][0])[1];
  }

  function closeBridge(message) {
    if (message && port) port.postMessage({ type: 'ended', message });
    port?.close();
    port = null;
    launchId = null;
    sentInitial = false;
    viewTime = 0;
    revision = -1;
    matchId = null;
  }

  function removeFrame() {
    closeBridge();
    frame?.remove();
    frame = null;
    node('jl-match-stage').hidden = true;
  }

  function setRoom(next) {
    const previous = room;
    room = next;
    const url = new URL(location.href);
    if (next) url.searchParams.set('room', next.id);
    else url.searchParams.delete('room');
    if (url.href !== location.href) history.replaceState(null, '', url);
    if (!next || next.status === 'closed') closeBridge(next?.reason || 'The lobby has ended.');
    // Open the match for everyone as soon as it starts (and after a refresh).
    if (next?.status === 'playing' && previous?.status !== 'playing' && !frame) launch();
    render();
  }

  function render() {
    const active = room?.status === 'playing' || room?.status === 'finished';
    const host = room?.host_id === actor;
    const connected = room ? room.members.filter(member => member.connected).length : 0;
    node('jl-discovery').hidden = !!room;
    node('jl-room').hidden = !room;
    for (const button of container.querySelectorAll('button')) button.disabled = busy;
    node('jl-long-code').disabled = busy;
    node('jl-members').textContent = room ? room.members
      .map(member => member.display_name + (member.user_id === room.host_id ? ' (host)' : '') + (member.connected ? '' : ' (away)')).join(' · ') : '';
    node('jl-invite').hidden = !room?.join_code;
    node('jl-invite').textContent = room?.join_code ? 'Room code: ' + room.join_code : '';
    const settings = room?.jinx_larry?.settings;
    const editable = room?.status === 'waiting' && host;
    node('jl-settings').hidden = !editable;
    for (const key of settingKeys) node('jl-' + key).disabled = !editable || configuring;
    if (settings && !configuring && !desiredSettings) for (const key of settingKeys) node('jl-' + key).value = String(settings[key]);
    node('jl-settings-text').textContent = settings
      ? [label('rounds', settings.rounds), label('questions', settings.questions), label('difficulty', settings.difficulty), label('seconds', settings.seconds), label('mode', settings.mode)].join(' · ')
      : '';
    node('jl-start').hidden = room?.status !== 'waiting' || !host;
    node('jl-start').disabled = busy || configuring || !room?.playable || connected < minPlayers;
    node('jl-launch').hidden = !active || !!frame;
    node('jl-match-leave').textContent = room?.status === 'playing' ? 'Leave match' : 'Close';
    const match = room?.jinx_larry?.match;
    node('jl-status').textContent = room?.status === 'waiting'
      ? (room.members.length < minPlayers ? `Waiting for players. Three to six can play (${room.members.length} here).`
        : connected < minPlayers ? 'Waiting for everyone to reconnect.' : host ? 'Ready. Start the match.' : 'Waiting for the host to start.')
      : room?.status === 'playing' ? (match ? `Match in progress: round ${match.round} of ${match.rounds}.` : 'Match in progress.')
      : room?.status === 'finished' ? 'The match is over. Create a new lobby to play again.'
      : room?.status === 'closed' ? room.reason || 'The lobby ended.' : '';
  }

  async function action(kind, id = room?.id ?? null, extra = {}) {
    const { data, error } = await client.rpc('room_action', {
      p_action: kind, p_lobby: id, p_connection: connection, p_game: gameId, ...extra,
    }).abortSignal(AbortSignal.timeout(10000));
    if (error || data?.error) throw error || { code: data.code, message: data.error };
    return data;
  }

  async function game(name, args) {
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
    const list = node('jl-rooms');
    const ids = new Set(data.map(lobby => lobby.id));
    for (const row of [...list.children]) if (!ids.has(row.dataset.id)) row.remove();
    for (const lobby of data) {
      let row = list.querySelector(`[data-id="${lobby.id}"]`);
      if (!row) {
        row = document.createElement('li');
        row.dataset.id = lobby.id;
        row.className = 'lobby-row';
        const text = document.createElement('span');
        const button = document.createElement('button');
        button.className = 'secondary';
        button.type = 'button';
        button.addEventListener('click', () => perform(async () => setRoom(await action('join', lobby.id))));
        row.append(text, button);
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
    node('jl-error').textContent = error.message || 'Could not reach the lobby. Try again.';
  }

  async function perform(task) {
    if (!actor || busy) return;
    busy = true;
    node('jl-error').textContent = '';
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
    if (view.server_now < viewTime || (!changed && (view.match?.rev ?? -1) < revision)) return;
    port.postMessage({ type: 'view', view, initial: initial || !sentInitial || changed });
    sentInitial = true;
    matchId = nextMatch;
    viewTime = view.server_now;
    revision = view.match?.rev ?? -1;
  }

  async function pollView() {
    if (!port || !room || viewing) return;
    viewing = true;
    const recipient = port;
    try {
      const view = await game('jinx_view', { p_lobby: room.id });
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
      void leaveMatch();
      render();
      return;
    }
    if (typeof data?.id !== 'string' || data.id.length > 64) return;
    const reply = error => boundPort.postMessage({ type: 'result', id: data.id, error: error ? (error.message || 'The action failed.') : null });
    try {
      if (data.type === 'submit' && typeof data.answer === 'string' && data.answer.length <= 200 && room) {
        const view = await game('jinx_action', {
          p_lobby: room.id, p_revision: Number.isInteger(data.revision) ? data.revision : null,
          p_action: 'submit', p_payload: { answer: data.answer },
        });
        if (boundPort === port) deliver(view);
        reply(view?.stale ? { message: 'The question moved on before your answer. Try again.' } : null);
      } else reply({ message: 'Unknown request.' });
    } catch (error) {
      reply(error);
    }
  }

  window.addEventListener('message', event => {
    if (!frame || event.origin !== destination.origin || event.source !== frame.contentWindow
      || event.data?.type !== 'jinx-larry-ready' || event.data.launch !== launchId) return;
    if (!(room?.status === 'playing' || room?.status === 'finished')) return;
    port?.close();
    const channel = new MessageChannel();
    port = channel.port1;
    const boundPort = port;
    matchId = null;
    sentInitial = false;
    viewTime = 0;
    revision = -1;
    boundPort.onmessage = ({ data }) => void onPortMessage(data, boundPort);
    const name = room?.members.find(member => member.user_id === actor)?.display_name
      ?? document.querySelector('#guest-name')?.textContent ?? '';
    frame.contentWindow.postMessage({ type: 'jinx-larry-connect', launch: launchId, name: name.slice(0, 24) }, destination.origin, [channel.port2]);
    nextView = 0;
  });

  function launch() {
    removeFrame();
    launchId = crypto.randomUUID();
    const url = new URL(destination);
    url.hash = new URLSearchParams({ 'game-hub': launchId, parent: location.origin }).toString();
    frame = document.createElement('iframe');
    frame.title = "Don't Jinx Larry match";
    frame.setAttribute('sandbox', 'allow-scripts allow-same-origin');
    frame.setAttribute('allow', 'autoplay');
    frame.src = url.href;
    node('jl-frame').append(frame);
    node('jl-match-stage').hidden = false;
    render();
  }

  function create(visibility) {
    return perform(async () => {
      const options = { p_visibility: visibility };
      if (visibility === 'private' && node('jl-long-code').checked) options.p_long_code = true;
      const id = await action('create', null, options);
      setRoom(await action('heartbeat', id));
    });
  }

  // Settings changes are captured when made and sent in order, latest last.
  let desiredSettings = null;
  let configuring = false;
  function configure() {
    if (!room || room.status !== 'waiting' || room.host_id !== actor) return;
    desiredSettings = Object.fromEntries(settingKeys.map(key => {
      const value = node('jl-' + key).value;
      return [key, key === 'difficulty' || key === 'mode' ? value : Number(value)];
    }));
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
        await game('jinx_action', { p_lobby: id, p_revision: null, p_action: 'configure', p_payload: wanted });
        const next = await action('snapshot', id);
        if (room?.id === id && !desiredSettings) setRoom(next);
      }
    } catch (error) {
      desiredSettings = null;
      showError(error);
    } finally {
      configuring = false;
      render();
    }
  }

  node('jl-create').onclick = () => create('public');
  node('jl-private').onclick = () => create('private');
  for (const key of settingKeys) node('jl-' + key).onchange = configure;
  node('jl-code').onsubmit = event => {
    event.preventDefault();
    void perform(async () => setRoom(await action('join_code', null, { p_code: node('jl-code-value').value })));
  };
  node('jl-start').onclick = () => perform(async () => {
    await action('start');
    setRoom(await action('snapshot'));
  });
  node('jl-launch').onclick = () => {
    if (room?.status === 'playing' || room?.status === 'finished') launch();
  };
  function leaveMatch() {
    return perform(async () => {
      removeFrame();
      if (room && room.status !== 'closed') await action('leave');
      setRoom(null);
    });
  }
  node('jl-leave').onclick = leaveMatch;
  node('jl-match-leave').onclick = () => {
    if (room?.status !== 'playing') { removeFrame(); render(); }
    else void leaveMatch();
  };
  node('jl-back').onclick = event => {
    if (!room) return;
    event.preventDefault();
    void perform(async () => {
      if (room.status !== 'closed') await action('leave');
      location.assign(node('jl-back').href);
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
    if (!port || now < nextView) return;
    nextView = now + (document.hidden ? 4000 : 1000);
    void pollView();
  }, 250);
}
