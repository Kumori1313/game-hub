BEGIN;

-- Board Game Night: one hub game holding six board games. This migration adds
-- the room, seats, bots, timers and RPCs; each game follows in its own
-- migration as board_<game>_{init,actors,moves,apply,bot,view,remove}. The
-- server owns every rule and secret; browsers only receive their own view.
SET local check_function_bodies = off;

INSERT INTO public.game_catalog(id,name,min_players,capacity,playable,contract_version,launch_path)
VALUES ('board-games','Board Game Night',2,6,false,2,'/board-games/');

CREATE TABLE game_private.board_games (
  id text PRIMARY KEY CHECK (id ~ '^[a-z]+$'),
  name text NOT NULL,
  min_players smallint NOT NULL CHECK (min_players >= 2),
  max_players smallint NOT NULL CHECK (max_players <= 6),
  turn_seconds smallint NOT NULL,
  playable boolean NOT NULL DEFAULT false,
  sort smallint NOT NULL
);

-- One row per board room. Per-player arrays are in turn order.
CREATE TABLE game_private.board_matches (
  lobby_id uuid PRIMARY KEY REFERENCES game_private.lobbies(id) ON DELETE CASCADE,
  game text NOT NULL REFERENCES game_private.board_games(id),
  revision integer NOT NULL DEFAULT 0,
  phase text NOT NULL DEFAULT 'waiting' CHECK (phase IN ('waiting','playing','finished')),
  state jsonb,
  deadline timestamptz,
  bot_at timestamptz,
  winner smallint,
  result text,
  settings jsonb NOT NULL,
  game_number integer NOT NULL DEFAULT 0,
  start_revision integer NOT NULL DEFAULT 0,
  seats smallint[] NOT NULL DEFAULT '{}',
  users uuid[] NOT NULL DEFAULT '{}',
  names text[] NOT NULL DEFAULT '{}',
  levels text[] NOT NULL DEFAULT '{}',
  strikes smallint[] NOT NULL DEFAULT '{}',
  rematch uuid[] NOT NULL DEFAULT '{}',
  event_seq integer NOT NULL DEFAULT 0
);

-- Numbered public log so clients can animate what changed. Holds no secrets.
CREATE TABLE game_private.board_events (
  lobby_id uuid NOT NULL REFERENCES game_private.board_matches(lobby_id) ON DELETE CASCADE,
  n integer NOT NULL,
  event jsonb NOT NULL,
  PRIMARY KEY (lobby_id, n)
);

-- Bot seats have no Auth user, session or lease.
CREATE TABLE game_private.board_bots (
  lobby_id uuid NOT NULL REFERENCES game_private.lobbies(id) ON DELETE CASCADE,
  seat smallint NOT NULL CHECK (seat BETWEEN 1 AND 6),
  level text NOT NULL CHECK (level IN ('easy','hard')),
  PRIMARY KEY (lobby_id, seat)
);

ALTER TABLE game_private.board_games ENABLE ROW LEVEL SECURITY;
ALTER TABLE game_private.board_matches ENABLE ROW LEVEL SECURITY;
ALTER TABLE game_private.board_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE game_private.board_bots ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON game_private.board_games, game_private.board_matches, game_private.board_events, game_private.board_bots
  FROM PUBLIC, anon, authenticated;

-- Shared rule helpers ---------------------------------------------------------

-- Uniform integer in [0, p_n) from the CSPRNG, with rejection sampling.
CREATE FUNCTION game_private.board_rand(p_n integer) RETURNS integer
LANGUAGE plpgsql SET search_path TO '' AS $$
declare v_bytes bytea; v_value bigint; v_limit bigint;
begin
  if p_n is null or p_n < 1 then raise exception 'Invalid random range.'; end if;
  v_limit := (4294967296 / p_n) * p_n;
  loop
    v_bytes := extensions.gen_random_bytes(4);
    v_value := (get_byte(v_bytes,0)::bigint << 24) | (get_byte(v_bytes,1)::bigint << 16)
             | (get_byte(v_bytes,2)::bigint << 8) | get_byte(v_bytes,3)::bigint;
    exit when v_value < v_limit;
  end loop;
  return (v_value % p_n)::integer;
end;
$$;

-- A random element of a JSON array.
CREATE FUNCTION game_private.board_pick(p_list jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select p_list -> game_private.board_rand(jsonb_array_length(p_list));
$$;

CREATE FUNCTION game_private.board_shuffle(p_list text[]) RETURNS text[]
LANGUAGE plpgsql SET search_path TO '' AS $$
declare v text[] := coalesce(p_list,'{}'); j integer; t text;
begin
  for i in reverse cardinality(v)..2 loop
    j := game_private.board_rand(i) + 1;
    t := v[i]; v[i] := v[j]; v[j] := t;
  end loop;
  return v;
end;
$$;

CREATE FUNCTION game_private.board_base(p_n integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select jsonb_build_object('n',p_n,'turn',0,'over',false,'winner',null,'reason',null,
    'out',(select jsonb_agg(false) from generate_series(1,p_n)));
$$;

CREATE FUNCTION game_private.board_finish(s jsonb, p_winner integer, p_reason text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select s || jsonb_build_object('over',true,'winner',p_winner,'reason',p_reason);
$$;

CREATE FUNCTION game_private.board_turn_actors(s jsonb) RETURNS integer[]
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select case when (s->>'over')::boolean then '{}'::integer[] else array[(s->>'turn')::integer] end;
$$;

-- Departure from a two-player game: the other player wins.
CREATE FUNCTION game_private.board_forfeit_two(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select jsonb_build_object(
    'state', game_private.board_finish(jsonb_set(s,array['out',p::text],'true'::jsonb), 1-p, 'forfeit'),
    'events', jsonb_build_array(jsonb_build_object('type','left','by',p)));
$$;

CREATE FUNCTION game_private.board_active(s jsonb) RETURNS integer
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select count(*)::integer from jsonb_array_elements_text(s->'out') x where x='false';
$$;

-- The player p_steps seats along, skipping players who left.
CREATE FUNCTION game_private.board_next(s jsonb, p_from integer, p_dir integer, p_steps integer) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare v_at integer := p_from; v_n integer := (s->>'n')::integer;
begin
  for k in 1..p_steps loop
    loop
      v_at := (v_at + p_dir + v_n) % v_n;
      exit when not (s->'out'->>v_at)::boolean;
    end loop;
  end loop;
  return v_at;
end;
$$;

-- Engine dispatch. p_game is always an id from board_games ([a-z]+).
CREATE FUNCTION game_private.board_engine_init(p_game text, p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r jsonb; begin execute format('select game_private.board_%s_init($1,$2)',p_game) into r using p_n,p_settings; return r; end;
$$;
CREATE FUNCTION game_private.board_engine_actors(p_game text, s jsonb) RETURNS integer[]
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r integer[]; begin execute format('select game_private.board_%s_actors($1)',p_game) into r using s; return r; end;
$$;
CREATE FUNCTION game_private.board_engine_moves(p_game text, s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r jsonb; begin execute format('select game_private.board_%s_moves($1,$2)',p_game) into r using s,p; return r; end;
$$;
CREATE FUNCTION game_private.board_engine_apply(p_game text, s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r jsonb; begin execute format('select game_private.board_%s_apply($1,$2,$3)',p_game) into r using s,p,m; return r; end;
$$;
CREATE FUNCTION game_private.board_engine_bot(p_game text, s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r jsonb; begin execute format('select game_private.board_%s_bot($1,$2,$3)',p_game) into r using s,p,p_level; return r; end;
$$;
CREATE FUNCTION game_private.board_engine_view(p_game text, s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r jsonb; begin execute format('select game_private.board_%s_view($1,$2)',p_game) into r using s,p; return r; end;
$$;
CREATE FUNCTION game_private.board_engine_remove(p_game text, s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare r jsonb; begin execute format('select game_private.board_%s_remove($1,$2)',p_game) into r using s,p; return r; end;
$$;

-- Match bookkeeping (callers hold the lobby row lock) -------------------------

CREATE FUNCTION game_private.board_ensure(p_lobby uuid) RETURNS void
LANGUAGE sql SET search_path TO '' AS $$
  insert into game_private.board_matches(lobby_id,game,settings)
  select p_lobby, g.id, jsonb_build_object('timer',g.turn_seconds,'rounds',1)
  from game_private.board_games g order by g.sort limit 1
  on conflict (lobby_id) do nothing;
$$;

CREATE FUNCTION game_private.board_emit(p_lobby uuid, p_events jsonb) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare v_event jsonb; v_n integer;
begin
  for v_event in select value from jsonb_array_elements(coalesce(p_events,'[]'::jsonb)) loop
    update game_private.board_matches set event_seq=event_seq+1 where lobby_id=p_lobby returning event_seq into v_n;
    insert into game_private.board_events(lobby_id,n,event) values(p_lobby,v_n,v_event);
  end loop;
end;
$$;

-- Sets the turn deadline and when a bot should next act.
CREATE FUNCTION game_private.board_schedule(p_lobby uuid, p_reset boolean, p_bot_moved boolean) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  m game_private.board_matches;
  v_secs integer;
  v_actor integer;
  v_wake boolean := false;
  v_delay interval := interval '1.2 seconds';
begin
  select * into strict m from game_private.board_matches where lobby_id=p_lobby;
  if m.phase<>'playing' then return; end if;
  if p_reset then
    v_secs := case when m.state->>'phase'='placing' then 60 else (m.settings->>'timer')::integer end;
    update game_private.board_matches
      set deadline=case when v_secs>0 then clock_timestamp()+make_interval(secs=>v_secs) end
      where lobby_id=p_lobby;
  end if;
  foreach v_actor in array game_private.board_engine_actors(m.game,m.state) loop
    v_wake := v_wake or m.levels[v_actor+1] is not null;
  end loop;
  if m.state->>'catch' is not null then
    -- Give people a little longer to press Catch! before a bot moves on.
    v_delay := interval '2.5 seconds';
    for p in 0..(m.state->>'n')::integer-1 loop
      v_wake := v_wake or (m.levels[p+1]='hard' and p<>(m.state->>'catch')::integer and not (m.state->'out'->>p)::boolean);
    end loop;
  end if;
  update game_private.board_matches set bot_at=case
      when not v_wake then null
      when p_reset or p_bot_moved or bot_at is null then clock_timestamp()+v_delay
      else bot_at end
    where lobby_id=p_lobby;
end;
$$;

CREATE FUNCTION game_private.board_store(p_lobby uuid, p_result jsonb) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare s jsonb := p_result->'state';
begin
  update game_private.board_matches set state=s, revision=revision+1 where lobby_id=p_lobby;
  perform game_private.board_emit(p_lobby,p_result->'events');
  if (s->>'over')::boolean then
    update game_private.board_matches set phase='finished', winner=(s->>'winner')::smallint, result=s->>'reason',
      deadline=null, bot_at=null where lobby_id=p_lobby;
  end if;
end;
$$;

-- p_kind is 'player', 'bot' or 'timeout'.
CREATE FUNCTION game_private.board_apply(p_lobby uuid, p integer, p_move jsonb, p_kind text) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  m game_private.board_matches;
  r jsonb;
  -- Catching and offering a draw never restart anyone's clock.
  v_side boolean := p_move->>'type' in ('catch','offer_draw');
begin
  select * into strict m from game_private.board_matches where lobby_id=p_lobby;
  r := game_private.board_engine_apply(m.game,m.state,p,p_move);
  if p_kind='player' and not v_side then
    update game_private.board_matches set strikes[p+1]=0 where lobby_id=p_lobby;
  end if;
  perform game_private.board_store(p_lobby,r);
  perform game_private.board_schedule(p_lobby,
    not v_side and (r->'state'->>'phase') is distinct from 'placing', p_kind='bot');
end;
$$;

-- A player leaves or forfeits.
CREATE FUNCTION game_private.board_depart(p_lobby uuid, p integer) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare m game_private.board_matches; v_acting boolean;
begin
  select * into strict m from game_private.board_matches where lobby_id=p_lobby;
  if m.phase<>'playing' or (m.state->'out'->>p)::boolean then return; end if;
  v_acting := p = any(game_private.board_engine_actors(m.game,m.state));
  perform game_private.board_store(p_lobby,game_private.board_engine_remove(m.game,m.state,p));
  perform game_private.board_schedule(p_lobby,v_acting,false);
end;
$$;

-- Applies whatever is due: at most one bot action, or one timeout.
CREATE FUNCTION game_private.board_tick(p_lobby uuid) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  m game_private.board_matches;
  v_actor integer;
  v_actors integer[];
  v_moves jsonb;
  v_move jsonb;
  v_strikes smallint;
begin
  select * into m from game_private.board_matches where lobby_id=p_lobby;
  if not found or m.phase<>'playing' then return; end if;
  v_actors := game_private.board_engine_actors(m.game,m.state);
  if m.bot_at is not null and clock_timestamp()>=m.bot_at then
    if m.state->>'catch' is not null then
      for p in 0..(m.state->>'n')::integer-1 loop
        if m.levels[p+1]='hard' and game_private.board_engine_moves(m.game,m.state,p) @> '[{"type":"catch"}]'::jsonb then
          perform game_private.board_apply(p_lobby,p,'{"type":"catch"}'::jsonb,'bot');
          return;
        end if;
      end loop;
    end if;
    foreach v_actor in array v_actors loop
      if m.levels[v_actor+1] is not null then
        perform game_private.board_apply(p_lobby,v_actor,
          game_private.board_engine_bot(m.game,m.state,v_actor,m.levels[v_actor+1]),'bot');
        return;
      end if;
    end loop;
  end if;
  if m.deadline is null or clock_timestamp()<m.deadline then return; end if;
  if m.state->>'phase'='placing' then
    -- Unplaced fleets are placed at random; this is not a strike.
    foreach v_actor in array v_actors loop
      perform game_private.board_apply(p_lobby,v_actor,'{"type":"place_fleet"}'::jsonb,'timeout');
    end loop;
    return;
  end if;
  v_actor := v_actors[1];
  if v_actor is null then return; end if;
  update game_private.board_matches set strikes[v_actor+1]=coalesce(strikes[v_actor+1],0)+1
    where lobby_id=p_lobby returning strikes[v_actor+1] into v_strikes;
  if v_strikes>=2 then
    perform game_private.board_depart(p_lobby,v_actor);
    return;
  end if;
  -- One timeout finishes the whole turn with random legal moves.
  for step in 1..30 loop
    select coalesce(jsonb_agg(x),'[]'::jsonb) into v_moves
      from jsonb_array_elements(game_private.board_engine_moves(m.game,m.state,v_actor)) x
      where x->>'type' not in ('resign','offer_draw','accept_draw','catch');
    exit when jsonb_array_length(v_moves)=0;
    v_move := game_private.board_pick(v_moves);
    perform game_private.board_apply(p_lobby,v_actor,v_move,'timeout');
    select * into strict m from game_private.board_matches where lobby_id=p_lobby;
    exit when m.phase<>'playing' or not v_actor = any(game_private.board_engine_actors(m.game,m.state));
    exit when m.state->>'chain' is null and m.state->>'die' is null and m.state->>'drawn' is null
      and v_move->>'type'<>'choose';
  end loop;
end;
$$;

-- Starts a new game. A rematch keeps the players and passes the first move on.
CREATE FUNCTION game_private.board_start(p_lobby uuid, p_rematch boolean) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  m game_private.board_matches;
  g game_private.board_games;
  v_seats smallint[]; v_users uuid[]; v_names text[]; v_levels text[];
  v_n integer; v_shift integer;
begin
  perform game_private.board_ensure(p_lobby);
  select * into strict m from game_private.board_matches where lobby_id=p_lobby;
  select * into strict g from game_private.board_games where id=m.game;
  if not g.playable then raise exception '% is not enabled.', g.name using errcode='55000'; end if;
  if p_rematch then
    v_seats:=m.seats; v_users:=m.users; v_names:=m.names; v_levels:=m.levels; v_shift:=1;
  else
    select array_agg(x.seat order by x.seat), array_agg(x.user_id order by x.seat),
           array_agg(x.name order by x.seat), array_agg(x.level order by x.seat)
      into v_seats,v_users,v_names,v_levels
    from (
      select seat,user_id,display_name as name,null::text as level from game_private.memberships where lobby_id=p_lobby
      union all
      select seat,null::uuid,'Bot '||seat,level from game_private.board_bots where lobby_id=p_lobby
    ) x;
  end if;
  v_n := coalesce(cardinality(v_seats),0);
  if v_n<g.min_players or v_n>g.max_players then
    raise exception '% needs % to % players.', g.name, g.min_players, g.max_players using errcode='55000';
  end if;
  if not exists(select 1 from unnest(v_users) u where u is not null) then
    raise exception 'A match needs at least one person.' using errcode='55000';
  end if;
  if not p_rematch then v_shift := game_private.board_rand(v_n); end if;
  v_shift := v_shift % v_n;
  update game_private.board_matches set
    phase='playing',
    seats=v_seats[v_shift+1:v_n]||v_seats[1:v_shift],
    users=v_users[v_shift+1:v_n]||v_users[1:v_shift],
    names=v_names[v_shift+1:v_n]||v_names[1:v_shift],
    levels=v_levels[v_shift+1:v_n]||v_levels[1:v_shift],
    strikes=array_fill(0::smallint,array[v_n]),
    state=game_private.board_engine_init(m.game,v_n,m.settings),
    revision=revision+1, start_revision=revision+1, game_number=game_number+1,
    winner=null, result=null, rematch='{}', deadline=null, bot_at=null
  where lobby_id=p_lobby;
  delete from game_private.board_events where lobby_id=p_lobby;
  perform game_private.board_schedule(p_lobby,true,false);
end;
$$;

-- Removes a person from the room, forfeiting a running game, then moves the
-- host or closes the room.
CREATE FUNCTION game_private.board_remove_member(p_lobby uuid, p_user uuid) RETURNS void
LANGUAGE plpgsql SET search_path TO '' AS $$
declare m game_private.board_matches; v_player integer; v_next uuid;
begin
  select * into m from game_private.board_matches where lobby_id=p_lobby;
  if found and m.phase='playing' then
    v_player := array_position(m.users,p_user)-1;
    if v_player is not null then perform game_private.board_depart(p_lobby,v_player); end if;
  end if;
  update game_private.board_matches set rematch=array_remove(rematch,p_user) where lobby_id=p_lobby;
  delete from game_private.memberships where lobby_id=p_lobby and user_id=p_user;
  select user_id into v_next from game_private.memberships where lobby_id=p_lobby order by seat limit 1;
  if v_next is null then
    perform game_private.close_lobby(p_lobby,'Everyone left.');
    update game_private.board_matches set deadline=null, bot_at=null where lobby_id=p_lobby;
  else
    update game_private.lobbies set host_id=v_next where id=p_lobby and host_id=p_user;
  end if;
end;
$$;

-- Hub room adapter ------------------------------------------------------------

CREATE FUNCTION game_private.board_summary(p_lobby uuid) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select jsonb_build_object(
    'game', coalesce(m.game,(select id from game_private.board_games order by sort limit 1)),
    'phase', coalesce(m.phase,'waiting'),
    'settings', coalesce(m.settings,'{"timer":30,"rounds":1}'::jsonb),
    'game_number', coalesce(m.game_number,0),
    'bots', coalesce((select jsonb_agg(jsonb_build_object('seat',b.seat,'level',b.level) order by b.seat)
      from game_private.board_bots b where b.lobby_id=p_lobby),'[]'::jsonb),
    'games', coalesce((select jsonb_agg(jsonb_build_object('id',g.id,'name',g.name,'min',g.min_players,
      'max',g.max_players,'timer',g.turn_seconds,'playable',g.playable) order by g.sort)
      from game_private.board_games g),'[]'::jsonb))
  from (select p_lobby as id) room left join game_private.board_matches m on m.lobby_id=room.id;
$$;

CREATE FUNCTION game_private.board_games_room_adapter(
  p_event text, p_lobby uuid, p_actor uuid, p_round integer, p_playable boolean
) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_room game_private.lobbies;
  m game_private.board_matches;
  v_user uuid;
begin
  if p_event='snapshot' then return jsonb_build_object('board',game_private.board_summary(p_lobby)); end if;
  if p_event='reserved_seats' then
    return (select coalesce(jsonb_agg(b.seat order by b.seat),'[]'::jsonb) from game_private.board_bots b where b.lobby_id=p_lobby);
  end if;
  if p_event not in ('start','rematch','cancel_rematch','leave','prune') then return null; end if;
  select * into strict v_room from game_private.lobbies where id=p_lobby;
  if p_event='start' then
    if not p_playable then raise exception 'Board Game Night is not enabled.'; end if;
    if v_room.status='playing' then return to_jsonb(p_lobby); end if;
    if v_room.status<>'waiting' then raise exception 'The room has ended.'; end if;
    perform game_private.board_start(p_lobby,false);
    update game_private.lobbies set status='playing' where id=p_lobby;
    perform game_private.sync_summary(p_lobby);
    return to_jsonb(p_lobby);
  elsif p_event in ('rematch','cancel_rematch') then
    if p_round is null then raise exception 'Round required.' using errcode='22023'; end if;
    if p_round<v_room.round then return game_private.room_snapshot(p_lobby); end if;
    select * into m from game_private.board_matches where lobby_id=p_lobby;
    if p_round<>v_room.round or v_room.status<>'playing' or m.lobby_id is null or m.phase<>'finished'
       or not p_actor = any(array_remove(m.users,null)) then
      raise exception 'This match cannot be restarted.';
    end if;
    if p_event='cancel_rematch' then
      update game_private.board_matches set rematch=array_remove(rematch,p_actor), revision=revision+1 where lobby_id=p_lobby;
    else
      if exists(select 1 from unnest(m.users) u where u is not null
          and not exists(select 1 from game_private.memberships x where x.lobby_id=p_lobby and x.user_id=u)) then
        raise exception 'A player has left. The host can change game instead.';
      end if;
      update game_private.board_matches
        set rematch=array_append(array_remove(rematch,p_actor),p_actor), revision=revision+1 where lobby_id=p_lobby;
      if not exists(select 1 from unnest(m.users) u where u is not null and u<>p_actor and not u = any(m.rematch)) then
        perform game_private.board_start(p_lobby,true);
        update game_private.lobbies set round=round+1 where id=p_lobby;
        perform game_private.sync_summary(p_lobby);
      end if;
    end if;
    return game_private.room_snapshot(p_lobby);
  elsif p_event='leave' then
    perform game_private.board_remove_member(p_lobby,p_actor);
    perform game_private.sync_summary(p_lobby);
    return 'true'::jsonb;
  end if;
  -- prune: prune_lobby holds the room lock and syncs the summary afterwards.
  delete from game_private.connections where lobby_id=p_lobby and expires_at<=now();
  for v_user in select x.user_id from game_private.memberships x where x.lobby_id=p_lobby
      and not exists(select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=x.user_id)
      order by x.seat loop
    perform game_private.board_remove_member(p_lobby,v_user);
  end loop;
  if (select status from game_private.lobbies where id=p_lobby)='playing' then
    perform game_private.board_tick(p_lobby);
  end if;
  return 'true'::jsonb;
end;
$$;

-- Keep every existing game's dispatcher exactly as it is and route only
-- board-games here, whichever other games were added before this migration.
ALTER FUNCTION game_private.dispatch_room_game(text,text,uuid,uuid,integer,boolean,boolean,jsonb)
  RENAME TO dispatch_room_game_before_board_games;

CREATE FUNCTION game_private.dispatch_room_game(
  p_game text, p_event text, p_lobby uuid DEFAULT NULL, p_actor uuid DEFAULT NULL,
  p_round integer DEFAULT NULL, p_legacy boolean DEFAULT false, p_playable boolean DEFAULT false,
  p_snapshot jsonb DEFAULT NULL
) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
begin
  if p_game='board-games' then
    if p_event='supported' then return 'true'::jsonb; end if;
    return game_private.board_games_room_adapter(p_event,p_lobby,p_actor,p_round,p_playable);
  end if;
  return game_private.dispatch_room_game_before_board_games(p_game,p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
end;
$$;

-- RPCs ------------------------------------------------------------------------

CREATE FUNCTION game_private.board_view_for(p_lobby uuid, p_actor uuid, p_since integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_room game_private.lobbies;
  m game_private.board_matches;
  v_you integer;
  v_live boolean;
begin
  perform game_private.board_ensure(p_lobby);
  select * into strict v_room from game_private.lobbies where id=p_lobby;
  select * into strict m from game_private.board_matches where lobby_id=p_lobby;
  v_you := array_position(m.users,p_actor)-1;
  v_live := m.phase='playing' and v_room.status='playing';
  return jsonb_build_object(
    'server_now', floor(extract(epoch from clock_timestamp())*1000),
    'deadline', floor(extract(epoch from m.deadline)*1000),
    'revision', m.revision, 'round', v_room.round, 'phase', m.phase, 'game', m.game,
    'game_number', m.game_number, 'settings', m.settings,
    'you', v_you, 'host', v_room.host_id=p_actor,
    'winner', m.winner, 'reason', m.result,
    'players', coalesce((select jsonb_agg(jsonb_build_object(
        'name', m.names[i], 'bot', m.levels[i],
        'out', coalesce((m.state->'out'->>(i-1))::boolean,false),
        'here', m.users[i] is null or exists(select 1 from game_private.memberships x where x.lobby_id=p_lobby and x.user_id=m.users[i]),
        'rematch', m.users[i] is null or m.users[i] = any(m.rematch)) order by i)
      from generate_subscripts(m.seats,1) i),'[]'::jsonb),
    'actors', case when v_live then to_jsonb(game_private.board_engine_actors(m.game,m.state)) else '[]'::jsonb end,
    'state', case when m.state is not null and v_you is not null then game_private.board_engine_view(m.game,m.state,v_you) end,
    'moves', case when v_live and v_you is not null then game_private.board_engine_moves(m.game,m.state,v_you) else '[]'::jsonb end,
    'events', coalesce((select jsonb_agg(e.event || jsonb_build_object('n',e.n) order by e.n)
      from game_private.board_events e where e.lobby_id=p_lobby and e.n>coalesce(p_since,0)),'[]'::jsonb),
    'last_n', m.event_seq);
end;
$$;

-- Validates the session and room membership and takes the room lock.
CREATE FUNCTION game_private.board_room(p_lobby uuid) RETURNS game_private.lobbies
LANGUAGE plpgsql SET search_path TO '' AS $$
declare v_actor uuid := game_private.valid_actor(); v_room game_private.lobbies;
begin
  if v_actor is null then raise exception 'Your session ended. Sign in again.' using errcode='PT401'; end if;
  perform game_private.consume_budget(v_actor);
  select * into v_room from game_private.lobbies where id=p_lobby for update;
  if not found or v_room.game_id<>'board-games' then raise exception 'Lobby not found.' using errcode='P0002'; end if;
  if not exists(select 1 from game_private.memberships x where x.lobby_id=p_lobby and x.user_id=v_actor) then
    raise exception 'You are not a member of this lobby.' using errcode='42501';
  end if;
  return v_room;
end;
$$;

CREATE FUNCTION game_private.create_board_room(
  p_capacity integer, p_visibility text, p_connection uuid, p_long_code boolean
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
declare v_id uuid;
begin
  v_id := (game_private.room_api('create',null,p_connection,'board-games',p_capacity,p_visibility,p_long_code=>p_long_code)#>>'{}')::uuid;
  perform game_private.board_ensure(v_id);
  return v_id;
end;
$$;

CREATE FUNCTION game_private.board_view(p_lobby uuid, p_since integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
declare v_room game_private.lobbies := game_private.board_room(p_lobby);
begin
  if v_room.status='playing' then perform game_private.board_tick(p_lobby); end if;
  return game_private.board_view_for(p_lobby,game_private.valid_actor(),p_since);
end;
$$;

CREATE FUNCTION game_private.board_configure(p_lobby uuid, p_game text, p_settings jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
declare
  v_room game_private.lobbies := game_private.board_room(p_lobby);
  m game_private.board_matches;
  g game_private.board_games;
  v_timer integer; v_rounds integer; v_people integer;
begin
  if v_room.host_id<>game_private.valid_actor() then raise exception 'Only the host can choose the game.' using errcode='42501'; end if;
  perform game_private.board_ensure(p_lobby);
  select * into strict m from game_private.board_matches where lobby_id=p_lobby;
  if not (v_room.status='waiting' or (v_room.status='playing' and m.phase='finished')) then
    raise exception 'The game cannot change during a match.' using errcode='55000';
  end if;
  if p_settings is not null and jsonb_typeof(p_settings)<>'object' then raise exception 'Settings must be an object.' using errcode='22023'; end if;
  select * into g from game_private.board_games where id=p_game;
  if not found or not g.playable then raise exception 'That game is not available.' using errcode='22023'; end if;
  select (select count(*) from game_private.memberships where lobby_id=p_lobby)
       + (select count(*) from game_private.board_bots where lobby_id=p_lobby) into v_people;
  if g.min_players>v_room.capacity or v_people>g.max_players then
    raise exception 'That game does not fit this room.' using errcode='22023';
  end if;
  v_timer := case when p_settings->>'timer' in ('0','30','45','60','120') then (p_settings->>'timer')::integer
    when p_settings->>'timer' is null then case when g.id=m.game then (m.settings->>'timer')::integer else g.turn_seconds end end;
  v_rounds := case when p_settings->>'rounds' in ('1','3') then (p_settings->>'rounds')::integer
    when p_settings->>'rounds' is null then (m.settings->>'rounds')::integer end;
  if v_timer is null or v_rounds is null then raise exception 'Unsupported setting.' using errcode='22023'; end if;
  if v_room.status='playing' then
    update game_private.lobbies set status='waiting' where id=p_lobby;
    delete from game_private.board_events where lobby_id=p_lobby;
  end if;
  update game_private.board_matches set game=g.id, settings=jsonb_build_object('timer',v_timer,'rounds',v_rounds),
    phase='waiting', state=null, deadline=null, bot_at=null, winner=null, result=null, rematch='{}', revision=revision+1
    where lobby_id=p_lobby;
  perform game_private.sync_summary(p_lobby);
  return game_private.room_snapshot(p_lobby);
end;
$$;

CREATE FUNCTION game_private.board_bot(p_lobby uuid, p_action text, p_seat integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
declare
  v_room game_private.lobbies := game_private.board_room(p_lobby);
  g game_private.board_games;
  v_seat smallint; v_people integer;
begin
  if v_room.host_id<>game_private.valid_actor() then raise exception 'Only the host can manage bots.' using errcode='42501'; end if;
  if p_action is null or p_action not in ('add','remove') then raise exception 'Invalid bot input.' using errcode='22023'; end if;
  perform game_private.prune_lobby(p_lobby);
  if (select status from game_private.lobbies where id=p_lobby)<>'waiting' then raise exception 'Bots can only change before a match.'; end if;
  perform game_private.board_ensure(p_lobby);
  select b.* into strict g from game_private.board_games b join game_private.board_matches m on m.game=b.id where m.lobby_id=p_lobby;
  if p_action='add' then
    if p_level is null or p_level not in ('easy','hard') then raise exception 'Choose an easy or hard bot.' using errcode='22023'; end if;
    select (select count(*) from game_private.memberships where lobby_id=p_lobby)
         + (select count(*) from game_private.board_bots where lobby_id=p_lobby) into v_people;
    select n::smallint into v_seat from generate_series(1,v_room.capacity) n
      where not exists(select 1 from game_private.memberships where lobby_id=p_lobby and seat=n)
        and not exists(select 1 from game_private.board_bots where lobby_id=p_lobby and seat=n) order by n limit 1;
    if v_seat is null or v_people>=g.max_players then raise exception 'There is no seat for another bot.'; end if;
    insert into game_private.board_bots(lobby_id,seat,level) values(p_lobby,v_seat,p_level);
  else
    delete from game_private.board_bots where lobby_id=p_lobby and seat=p_seat;
    if not found then raise exception 'That seat is not a bot.'; end if;
  end if;
  perform game_private.sync_summary(p_lobby);
  return game_private.room_snapshot(p_lobby);
end;
$$;

CREATE FUNCTION game_private.board_action(p_lobby uuid, p_revision integer, p_action text, p_payload jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO '' AS $$
declare
  v_room game_private.lobbies := game_private.board_room(p_lobby);
  v_actor uuid := game_private.valid_actor();
  m game_private.board_matches;
  v_payload jsonb := coalesce(p_payload,'{}'::jsonb);
  v_player integer;
  v_move jsonb;
  v_moves jsonb;
  v_key text;
begin
  if p_action is null or p_action not in ('drop','move','place_fleet','fire','play','draw','pass','catch','choose','roll','move_token','resign','offer_draw','accept_draw') then
    raise exception 'Unknown action.' using errcode='22023';
  end if;
  if jsonb_typeof(v_payload)<>'object' or octet_length(v_payload::text)>2000 then raise exception 'Invalid move.' using errcode='22023'; end if;
  if not (select g.playable from public.game_catalog g where g.id='board-games') then
    raise exception 'Board Game Night is not enabled.' using errcode='55000';
  end if;
  if not exists(select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=v_actor and c.expires_at>now()) then
    raise exception 'Your seat is not connected. Reopen the lobby.' using errcode='42501';
  end if;
  if v_room.status='playing' then perform game_private.board_tick(p_lobby); end if;
  select * into m from game_private.board_matches where lobby_id=p_lobby;
  -- Placing a fleet and catching do not depend on what else changed, so they
  -- accept an older revision from the same game. Nothing else is ever replayed.
  if m.lobby_id is null or m.phase<>'playing' or v_room.status<>'playing' or p_revision is null
     or (p_revision<>m.revision and not (p_action in ('place_fleet','catch') and p_revision>=m.start_revision and p_revision<m.revision)) then
    return game_private.board_view_for(p_lobby,v_actor,0) || jsonb_build_object('stale',true);
  end if;
  v_player := array_position(m.users,v_actor)-1;
  if v_player is null or (m.state->'out'->>v_player)::boolean then raise exception 'You are not playing in this match.' using errcode='55000'; end if;
  v_moves := game_private.board_engine_moves(m.game,m.state,v_player);
  if p_action='place_fleet' then
    if not v_moves @> '[{"type":"place_fleet"}]'::jsonb or game_private.board_fleet_build(v_payload->'ships') is null then
      raise exception 'Invalid fleet placement.' using errcode='22023';
    end if;
    v_move := jsonb_build_object('type','place_fleet','ships',v_payload->'ships');
  else
    v_move := jsonb_build_object('type',p_action);
    foreach v_key in array array['col','from','to','promo','cell','card','color','token'] loop
      if v_payload ? v_key then v_move := v_move || jsonb_build_object(v_key,v_payload->v_key); end if;
    end loop;
    if not exists(select 1 from jsonb_array_elements(v_moves) x where x=v_move) then
      raise exception 'That move is not allowed.' using errcode='22023';
    end if;
    if p_action='play' and v_payload->'last'='true'::jsonb then v_move := v_move || '{"last":true}'::jsonb; end if;
  end if;
  perform game_private.board_apply(p_lobby,v_player,v_move,'player');
  return game_private.board_view_for(p_lobby,v_actor,0);
end;
$$;

CREATE FUNCTION public.create_board_room(
  p_capacity integer DEFAULT 2, p_visibility text DEFAULT 'public', p_connection uuid DEFAULT NULL, p_long_code boolean DEFAULT false
) RETURNS uuid LANGUAGE sql SET search_path TO '' AS $$
  select game_private.create_board_room(p_capacity,p_visibility,p_connection,p_long_code);
$$;
CREATE FUNCTION public.board_view(p_lobby uuid, p_since integer DEFAULT 0) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_view(p_lobby,p_since); $$;
CREATE FUNCTION public.board_configure(p_lobby uuid, p_game text, p_settings jsonb DEFAULT NULL) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_configure(p_lobby,p_game,p_settings); $$;
CREATE FUNCTION public.board_bot(p_lobby uuid, p_action text, p_seat integer DEFAULT NULL, p_level text DEFAULT NULL) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_bot(p_lobby,p_action,p_seat,p_level); $$;
CREATE FUNCTION public.board_action(p_lobby uuid, p_revision integer, p_action text, p_payload jsonb DEFAULT '{}') RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_action(p_lobby,p_revision,p_action,p_payload); $$;

-- Grants: nothing is executable by browsers except the five RPCs.
DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where (n.nspname='game_private' and (p.proname like 'board\_%' or p.proname in ('create_board_room','dispatch_room_game')))
       or (n.nspname='public' and p.proname in ('create_board_room','board_view','board_configure','board_bot','board_action'))
  loop
    execute format('revoke all on function %s from public, anon, authenticated', f);
  end loop;
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname in ('game_private','public') and p.proname in ('create_board_room','board_view','board_configure','board_bot','board_action')
  loop
    execute format('grant execute on function %s to authenticated', f);
    if f::text not like 'game_private.%' then execute format('grant execute on function %s to service_role', f); end if;
  end loop;
end;
$$;

NOTIFY pgrst,'reload schema';
COMMIT;
