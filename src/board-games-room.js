// Board Game Night lobby and match bridge. The hub owns identity, lobbies,
// codes, seats and Start. Rules, bots and hidden hands and fleets live in SQL
// (board_view / board_action). The game runs in a frame on its own origin and
// receives only this player's view over a MessagePort bound to that origin, the
// frame and a launch id. No session token or room code reaches the frame.
const gameId = 'board-games';
const timers = [['0', 'No timer'], ['30', '30 s'], ['45', '45 s'], ['60', '60 s'], ['120', '2 min']];
const lengths = [['1', '1 round'], ['3', 'Best of 3']];
const actions = new Set(['drop', 'move', 'place_fleet', 'fire', 'play', 'draw', 'pass', 'catch', 'choose',
  'roll', 'move_token', 'resign', 'offer_draw', 'accept_draw']);

export function mountBoardGamesRoom(container, client, destination) {
  container.setAttribute('aria-labelledby', 'bg-title');
  const options = list => list.map(([value, label]) => `<option value="${value}">${label}</option>`).join('');
  container.innerHTML = `<h2 id="bg-title">Board Game Night</h2>
    <p class="hint">Drop Four, Checkers, Chess, Fleet Command, Wild Cards and Ludo. Bots can fill empty seats.</p>
    <div id="bg-discovery">
      <label for="bg-capacity">Seats</label>
      <select id="bg-capacity">${options([2, 3, 4, 5, 6].map(n => [n, n + ' seats']))}</select>
      <div class="bg-actions">
        <button class="button" type="button" id="bg-create">Create public lobby</button>
        <button class="secondary" type="button" id="bg-private">Create code-only lobby</button>
      </div>
      <label class="long-code-option"><input type="checkbox" id="bg-long-code" /> Use a 16-character code</label>
      <form class="code-entry" id="bg-code">
        <label for="bg-code-value">Room code</label>
        <div class="input-line">
          <input id="bg-code-value" autocomplete="off" maxlength="32" required />
          <button class="secondary" type="submit">Join with code</button>
        </div>
      </form>
      <ul class="bg-list" id="bg-rooms"></ul>
    </div>
    <div id="bg-room" hidden>
      <ul class="bg-list" id="bg-members" aria-label="Players"></ul>
      <p id="bg-invite" hidden></p>
      <div id="bg-settings">
        <div class="bg-fields">
          <div><label for="bg-game">Game</label><select id="bg-game"></select></div>
          <div><label for="bg-timer">Turn timer</label><select id="bg-timer">${options(timers)}</select></div>
          <div id="bg-rounds-field"><label for="bg-rounds">Match length</label><select id="bg-rounds">${options(lengths)}</select></div>
        </div>
        <div class="bg-actions" id="bg-bot-actions">
          <button class="secondary" type="button" id="bg-add-easy">Add easy bot</button>
          <button class="secondary" type="button" id="bg-add-hard">Add hard bot</button>
        </div>
      </div>
      <p id="bg-settings-text"></p>
      <div class="bg-actions">
        <button class="button" type="button" id="bg-start" hidden>Start match</button>
        <button class="button" type="button" id="bg-launch" hidden>Reopen match</button>
        <button class="secondary" type="button" id="bg-leave">Leave lobby</button>
      </div>
    </div>
    <div class="cs-match-stage bg-stage" id="bg-match-stage" hidden>
      <div class="cs-match-bar"><span>Board Game Night</span>
        <button type="button" class="secondary" id="bg-match-leave">Leave match</button>
      </div>
      <div id="bg-frame"></div>
    </div>
    <p id="bg-status" role="status"></p>
    <p id="bg-error" class="error" role="alert"></p>
    <a href="/game-hub/" id="bg-back">Back to games</a>`;
  const node = id => container.querySelector('#' + id);
  const connection = crypto.randomUUID();
  let actor, room, frame, port, launchId;
  let busy = false;
  let syncing = false;
  let viewing = false;
  let ended = false;
  let nextHeartbeat = 0;
  let nextView = 0;
  let confirmUntil = 0;
  let since = 0;
  let revision = 0;
  let viewRound = 0;
  let phase = null;
  let listed = '';

  const isHost = () => room?.host_id === actor;
  const finished = () => (phase ?? room?.board?.phase) === 'finished';
  const inMatch = () => room?.status === 'playing' && !finished();
  const chosenGame = () => room?.board?.games.find(game => game.id === room.board.game);

  function removeFrame() {
    port?.close();
    port = null;
    launchId = null;
    since = 0;
    revision = 0;
    phase = null;
    ended = false;
    frame?.remove();
    frame = null;
    node('bg-match-stage').hidden = true;
  }

  /** Tells the frame the table is gone and leaves it on screen to say so. */
  function endMatch(message) {
    if (!port) return removeFrame();
    if (!ended) port.postMessage({ type: 'ended', message });
    ended = true;
  }

  function setRoom(next) {
    const previous = room;
    room = next;
    const url = new URL(location.href);
    if (next) url.searchParams.set('room', next.id);
    else url.searchParams.delete('room');
    if (url.href !== location.href) history.replaceState(null, '', url);
    if (frame && (!next || next.status === 'closed')) endMatch(next?.reason || 'The lobby has ended.');
    // The host picked another game, so everyone returns to the waiting room.
    else if (frame && next.status === 'waiting') removeFrame();
    // Open the match for everyone as it starts, after a rematch and after a refresh.
    if (next?.status === 'playing' && !frame && (previous?.status !== 'playing' || previous.round !== next.round)) launch();
    render();
  }

  function renderMembers() {
    const rows = [
      ...room.members.map(member => ({
        seat: member.seat,
        text: member.display_name + (member.user_id === room.host_id ? ' (host)' : '') + (member.connected ? '' : ' (away)'),
      })),
      ...(room.board?.bots ?? []).map(bot => ({ seat: bot.seat, text: `Bot ${bot.seat} · ${bot.level}`, bot: true })),
    ].sort((a, b) => a.seat - b.seat);
    const removable = isHost() && room.status === 'waiting';
    const signature = JSON.stringify([rows, removable]);
    if (signature !== listed) {
      listed = signature;
      node('bg-members').replaceChildren(...rows.map(row => {
        const item = document.createElement('li');
        const label = document.createElement('span');
        label.textContent = row.text;
        item.append(label);
        if (row.bot && removable) {
          const remove = document.createElement('button');
          remove.type = 'button';
          remove.className = 'secondary';
          remove.textContent = 'Remove';
          remove.setAttribute('aria-label', `Remove bot ${row.seat}`);
          remove.onclick = () => bot('remove', row.seat);
          item.append(remove);
        }
        return item;
      }));
    }
    for (const button of node('bg-members').querySelectorAll('button')) button.disabled = busy;
  }

  function statusText(people) {
    const game = chosenGame();
    if (room.status === 'closed') return room.reason || 'The lobby ended.';
    if (room.status === 'playing') return finished() ? 'Game over.' : 'Match in progress.';
    if (!room.playable) return 'Board Game Night is not open yet.';
    if (!game) return '';
    if (people < game.min) return `${game.name} needs ${game.min} players. Invite someone or add a bot.`;
    if (people > game.max) return `${game.name} is for up to ${game.max} players. Pick another game or free a seat.`;
    return isHost() ? 'Ready. Start the match.' : 'Waiting for the host to start.';
  }

  function render() {
    node('bg-discovery').hidden = !!room;
    node('bg-room').hidden = !room;
    for (const control of container.querySelectorAll('button, select, input')) control.disabled = busy;
    if (!room) {
      node('bg-status').textContent = '';
      return;
    }
    const info = room.board;
    const game = chosenGame();
    const people = room.members.length + (info?.bots.length ?? 0);
    const waiting = room.status === 'waiting';
    renderMembers();
    node('bg-invite').hidden = !room.join_code;
    node('bg-invite').textContent = room.join_code ? 'Room code: ' + room.join_code : '';
    node('bg-settings').hidden = !(isHost() && room.playable && (waiting || (room.status === 'playing' && finished())));
    if (info && !sending && !desired) {
      const select = node('bg-game');
      const fits = info.games.filter(entry => entry.playable && entry.min <= room.capacity && people <= entry.max);
      const wanted = fits.some(entry => entry.id === info.game) || !game ? fits : [game, ...fits];
      const signature = wanted.map(entry => entry.id).join();
      if (select.dataset.games !== signature) {
        select.dataset.games = signature;
        select.replaceChildren(...wanted.map(entry => new Option(entry.name, entry.id)));
      }
      select.value = info.game;
      node('bg-timer').value = String(info.settings.timer);
      node('bg-rounds').value = String(info.settings.rounds);
    }
    node('bg-rounds-field').hidden = info?.game !== 'wildcards';
    node('bg-settings-text').textContent = game ? [game.name,
      (timers.find(([value]) => value === String(info.settings.timer)) ?? timers[0])[1],
      ...(info.game === 'wildcards' ? [lengths[info.settings.rounds === 3 ? 1 : 0][1]] : [])].join(' · ') : '';
    node('bg-bot-actions').hidden = !waiting;
    const full = people >= Math.min(room.capacity, game?.max ?? room.capacity);
    node('bg-add-easy').disabled = node('bg-add-hard').disabled = busy || full;
    node('bg-start').hidden = !waiting || !isHost();
    node('bg-start').disabled = busy || sending || !room.playable || !game?.playable || people < game.min || people > game.max;
    node('bg-launch').hidden = room.status !== 'playing' || !!frame;
    if (Date.now() >= confirmUntil) node('bg-match-leave').textContent = inMatch() ? 'Leave match' : 'Return to lobby';
    node('bg-status').textContent = statusText(people);
  }

  async function rpc(name, args) {
    const { data, error } = await client.rpc(name, args).abortSignal(AbortSignal.timeout(10000));
    if (error) throw error;
    return data;
  }

  async function action(kind, id = room?.id ?? null, extra = {}) {
    const data = await rpc('room_action', { p_action: kind, p_lobby: id, p_connection: connection, p_game: gameId, ...extra });
    if (data?.error) throw { code: data.code, message: data.error };
    return data;
  }

  async function refreshRooms() {
    const { data, error } = await client.from('lobby_summaries').select('id,title,player_count,capacity')
      .eq('game_id', gameId).eq('status', 'waiting').order('created_at', { ascending: false }).limit(25)
      .abortSignal(AbortSignal.timeout(10000));
    if (error) throw error;
    if (room || !actor) return;
    const list = node('bg-rooms');
    const ids = new Set(data.map(lobby => lobby.id));
    for (const row of [...list.children]) if (!ids.has(row.dataset.id)) row.remove();
    for (const lobby of data) {
      let row = list.querySelector(`[data-id="${lobby.id}"]`);
      if (!row) {
        row = document.createElement('li');
        row.dataset.id = lobby.id;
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
        if (room?.id === id && !busy && !sending) setRoom(current);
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
    node('bg-error').textContent = error.message || 'Could not reach the lobby. Try again.';
  }

  async function perform(task) {
    if (!actor || busy) return;
    busy = true;
    node('bg-error').textContent = '';
    render();
    try { await task(); }
    catch (error) { showError(error); }
    finally {
      busy = false;
      render();
      if (!room) void sync();
    }
  }

  /** Sends the caller's view to the frame, never an older one over a newer one. */
  function deliver(view) {
    if (!port || !view || view.phase === 'waiting' || view.revision < revision) return;
    port.postMessage({ type: 'view', view });
    revision = view.revision;
    since = view.last_n;
    viewRound = view.round;
    if (view.phase !== phase) {
      phase = view.phase;
      render();
    }
  }

  async function pollView() {
    if (!port || ended || room?.status !== 'playing' || viewing) return;
    viewing = true;
    const recipient = port;
    try {
      const view = await rpc('board_view', { p_lobby: room.id, p_since: since });
      if (recipient === port) deliver(view);
    } catch (error) {
      if (recipient === port && (error.code === '42501' || error.code === 'P0002')) endMatch('You are no longer in this lobby.');
      else showError(error);
    } finally {
      viewing = false;
    }
  }

  async function onPortMessage(data, boundPort) {
    if (boundPort !== port) return;
    if (data?.type === 'exit') {
      removeFrame();
      render();
      return;
    }
    if (!room) return;
    if (data?.type === 'lobby') {
      if (isHost() && finished()) void perform(async () => setRoom(await rpc('board_configure',
        { p_lobby: room.id, p_game: room.board.game, p_settings: null })));
      return;
    }
    if (typeof data?.id !== 'string' || data.id.length > 64) return;
    const reply = error => boundPort.postMessage({ type: 'result', id: data.id, error: error ? (error.message || 'The action failed.') : null });
    try {
      if (data.type === 'action' && actions.has(data.action) && data.payload && typeof data.payload === 'object') {
        const view = await rpc('board_action', {
          p_lobby: room.id, p_revision: Number.isInteger(data.revision) ? data.revision : null,
          p_action: data.action, p_payload: data.payload,
        });
        if (boundPort === port) deliver(view);
        reply(view?.stale ? { message: 'The table changed before your move. Try again.' } : null);
      } else if (data.type === 'rematch' && finished()) {
        setRoom(await action(data.cancel === true ? 'cancel_rematch' : 'rematch', room.id, { p_round: viewRound }));
        nextView = 0;
        reply(null);
      } else reply({ message: 'Unknown request.' });
    } catch (error) {
      reply(error);
    }
  }

  window.addEventListener('message', event => {
    if (!frame || event.origin !== destination.origin || event.source !== frame.contentWindow
      || event.data?.type !== 'board-games-ready' || event.data.launch !== launchId) return;
    port?.close();
    const channel = new MessageChannel();
    port = channel.port1;
    const boundPort = port;
    since = 0;
    revision = 0;
    phase = null;
    ended = false;
    boundPort.onmessage = ({ data }) => void onPortMessage(data, boundPort);
    frame.contentWindow.postMessage({ type: 'board-games-connect', launch: launchId }, destination.origin, [channel.port2]);
    nextView = 0;
  });

  function launch() {
    removeFrame();
    launchId = crypto.randomUUID();
    const url = new URL(destination);
    url.hash = new URLSearchParams({ 'game-hub': launchId, parent: location.origin }).toString();
    frame = document.createElement('iframe');
    frame.title = 'Board Game Night match';
    frame.setAttribute('sandbox', 'allow-scripts allow-same-origin');
    frame.setAttribute('allow', 'autoplay');
    frame.src = url.href;
    node('bg-frame').append(frame);
    node('bg-match-stage').hidden = false;
  }

  function create(visibility) {
    return perform(async () => {
      const args = { p_capacity: Number(node('bg-capacity').value), p_visibility: visibility, p_connection: connection };
      if (visibility === 'private' && node('bg-long-code').checked) args.p_long_code = true;
      const id = await rpc('create_board_room', args);
      setRoom(await action('heartbeat', id));
    });
  }

  function bot(kind, seat = null, level = null) {
    return perform(async () => setRoom(await rpc('board_bot', { p_lobby: room.id, p_action: kind, p_seat: seat, p_level: level })));
  }

  // Settings changes are captured when made and sent in order, latest last.
  let desired = null;
  let sending = false;
  function configure(settings) {
    if (!room || !isHost()) return;
    desired = { game: node('bg-game').value, settings };
    if (!sending) void sendSettings();
  }
  async function sendSettings() {
    sending = true;
    node('bg-error').textContent = '';
    render();
    const id = room.id;
    try {
      while (desired) {
        const wanted = desired;
        desired = null;
        const next = await rpc('board_configure', { p_lobby: id, p_game: wanted.game, p_settings: wanted.settings });
        if (room?.id === id && !desired) setRoom(next);
      }
    } catch (error) {
      desired = null;
      showError(error);
    } finally {
      sending = false;
      render();
    }
  }

  function leaveMatch() {
    return perform(async () => {
      removeFrame();
      if (room && room.status !== 'closed') await action('leave');
      setRoom(null);
    });
  }

  node('bg-create').onclick = () => create('public');
  node('bg-private').onclick = () => create('private');
  node('bg-add-easy').onclick = () => bot('add', null, 'easy');
  node('bg-add-hard').onclick = () => bot('add', null, 'hard');
  // A new game starts from its own default timer.
  node('bg-game').onchange = () => configure(null);
  node('bg-timer').onchange = node('bg-rounds').onchange = () => configure({
    timer: Number(node('bg-timer').value), rounds: Number(node('bg-rounds').value),
  });
  node('bg-code').onsubmit = event => {
    event.preventDefault();
    void perform(async () => setRoom(await action('join_code', null, { p_code: node('bg-code-value').value })));
  };
  node('bg-start').onclick = () => perform(async () => {
    await action('start');
    setRoom(await action('snapshot'));
  });
  node('bg-launch').onclick = () => {
    if (room?.status === 'playing') launch();
    render();
  };
  node('bg-leave').onclick = leaveMatch;
  node('bg-match-leave').onclick = () => {
    if (!inMatch() || ended) {
      removeFrame();
      render();
    } else if (Date.now() < confirmUntil) {
      confirmUntil = 0;
      void leaveMatch();
    } else {
      // Leaving forfeits, so a single slip must not do it.
      confirmUntil = Date.now() + 3000;
      node('bg-match-leave').textContent = 'Press again to forfeit';
      setTimeout(render, 3100);
    }
  };
  node('bg-back').onclick = event => {
    if (!room) return;
    event.preventDefault();
    void perform(async () => {
      if (room.status !== 'closed') await action('leave');
      location.assign(node('bg-back').href);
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
