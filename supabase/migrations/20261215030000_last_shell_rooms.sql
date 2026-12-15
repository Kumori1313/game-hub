BEGIN;

-- Last Shell: a two-player, turn-based shotgun duel. The server owns every rule
-- and the secret shell order; browsers only ever receive their own view.
-- Stays playable=false until the game is released.
INSERT INTO public.game_catalog(id,name,min_players,capacity,playable,contract_version,launch_path)
VALUES ('last-shell','Last Shell',2,2,false,2,'/last-shell/');

SET local check_function_bodies = off;

-- Host-chosen settings for a waiting lobby. Locked once the match starts.
CREATE TABLE "game_private"."shell_settings" (
  "lobby_id" uuid     NOT NULL,
  "arena"    text     NOT NULL DEFAULT 'random',
  "best_of"  smallint NOT NULL DEFAULT 3,
  CONSTRAINT "shell_settings_pkey" PRIMARY KEY (lobby_id),
  CONSTRAINT "shell_settings_arena_check" CHECK (arena IN ('bunker','casino','ship','saloon','random')),
  CONSTRAINT "shell_settings_best_of_check" CHECK (best_of IN (1,3,5))
);

-- Public match state. Arrays are indexed by seat (1 or 2).
CREATE TABLE "game_private"."shell_matches" (
  "lobby_id"        uuid        NOT NULL,
  "match_id"        uuid        NOT NULL DEFAULT gen_random_uuid(),
  "revision"        integer     NOT NULL DEFAULT 0,
  "status"          text        NOT NULL,
  "arena"           text        NOT NULL,
  "best_of"         smallint    NOT NULL,
  "round"           smallint    NOT NULL DEFAULT 1,
  "wins"            smallint[]  NOT NULL DEFAULT '{0,0}',
  "health"          smallint[]  NOT NULL DEFAULT '{4,4}',
  "turn_seat"       smallint    NOT NULL,
  "deadline"        timestamptz,
  "load_no"         integer     NOT NULL DEFAULT 0,
  "counts_known"    boolean     NOT NULL DEFAULT true,
  "overcharged"     boolean     NOT NULL DEFAULT false,
  "skip_seat"       smallint,
  "tripwire_locked" smallint,
  "winner"          smallint,
  "forfeit"         boolean     NOT NULL DEFAULT false,
  "rematch"         smallint[]  NOT NULL DEFAULT '{}',
  "event_seq"       integer     NOT NULL DEFAULT 0,
  "seat_users"      uuid[]      NOT NULL,
  CONSTRAINT "shell_matches_pkey" PRIMARY KEY (lobby_id),
  CONSTRAINT "shell_matches_status_check" CHECK (status IN ('playing','finished')),
  CONSTRAINT "shell_matches_arena_check" CHECK (arena IN ('bunker','casino','ship','saloon')),
  CONSTRAINT "shell_matches_best_of_check" CHECK (best_of IN (1,3,5)),
  CONSTRAINT "shell_matches_turn_check" CHECK (turn_seat IN (1,2)),
  CONSTRAINT "shell_matches_shape_check" CHECK (cardinality(wins)=2 AND cardinality(health)=2 AND cardinality(seat_users)=2),
  CONSTRAINT "shell_matches_health_check" CHECK (health[1] BETWEEN 0 AND 4 AND health[2] BETWEEN 0 AND 4),
  CONSTRAINT "shell_matches_skip_check" CHECK (skip_seat IS NULL OR skip_seat IN (1,2)),
  CONSTRAINT "shell_matches_winner_check" CHECK (winner IS NULL OR winner IN (1,2))
);

-- The remaining shell order (index 1 is chambered, true is live) and the one
-- private X-Ray result. Never readable by a browser.
CREATE TABLE "game_private"."shell_secrets" (
  "lobby_id"   uuid      NOT NULL,
  "shells"     boolean[] NOT NULL DEFAULT '{}',
  "xray_seat"  smallint,
  "xray_live"  boolean,
  CONSTRAINT "shell_secrets_pkey" PRIMARY KEY (lobby_id),
  CONSTRAINT "shell_secrets_size_check" CHECK (cardinality(shells) <= 8)
);

CREATE TABLE "game_private"."shell_items" (
  "lobby_id" uuid     NOT NULL,
  "seat"     smallint NOT NULL,
  "slot"     smallint NOT NULL,
  "item"     text     NOT NULL,
  CONSTRAINT "shell_items_pkey" PRIMARY KEY (lobby_id, seat, slot),
  CONSTRAINT "shell_items_seat_check" CHECK (seat IN (1,2)),
  CONSTRAINT "shell_items_slot_check" CHECK (slot BETWEEN 0 AND 5),
  CONSTRAINT "shell_items_item_check" CHECK (item IN ('xray','pry','stim','tripwire','overcharge','polarity','crank'))
);

-- Numbered public log so clients can animate what happened. Holds no secrets.
CREATE TABLE "game_private"."shell_events" (
  "lobby_id"   uuid        NOT NULL,
  "seq"        integer     NOT NULL,
  "kind"       text        NOT NULL,
  "data"       jsonb       NOT NULL DEFAULT '{}',
  "created_at" timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT "shell_events_pkey" PRIMARY KEY (lobby_id, seq)
);

ALTER TABLE "game_private"."shell_settings" ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."shell_matches"  ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."shell_secrets"  ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."shell_items"    ENABLE ROW LEVEL SECURITY;
ALTER TABLE "game_private"."shell_events"   ENABLE ROW LEVEL SECURITY;

-- Uniform integer in [0, p_n) from the CSPRNG, with rejection sampling.
CREATE OR REPLACE FUNCTION game_private.shell_rand (
  p_n integer
)
  RETURNS integer
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_bytes bytea;
  v_value bigint;
  v_limit bigint;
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
$function$;

-- Fisher-Yates shuffle.
CREATE OR REPLACE FUNCTION game_private.shell_shuffle (
  p_shells boolean[]
)
  RETURNS boolean[]
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_shells boolean[] := coalesce(p_shells,'{}');
  v_i integer;
  v_j integer;
  v_t boolean;
begin
  for v_i in reverse coalesce(array_length(v_shells,1),0)..2 loop
    v_j := game_private.shell_rand(v_i) + 1;
    v_t := v_shells[v_i];
    v_shells[v_i] := v_shells[v_j];
    v_shells[v_j] := v_t;
  end loop;
  return v_shells;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_emit (
  p_lobby uuid,
  p_kind  text,
  p_data  jsonb
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_seq integer;
begin
  update game_private.shell_matches set event_seq=event_seq+1 where lobby_id=p_lobby returning event_seq into v_seq;
  insert into game_private.shell_events(lobby_id,seq,kind,data) values(p_lobby,v_seq,p_kind,coalesce(p_data,'{}'::jsonb));
  delete from game_private.shell_events where lobby_id=p_lobby and seq <= v_seq-200;
end;
$function$;

-- Two random items for one seat, holding at most six. Returns the kept items.
CREATE OR REPLACE FUNCTION game_private.shell_deal (
  p_lobby uuid,
  p_seat  smallint
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_kinds text[] := array['xray','pry','stim','tripwire','overcharge','polarity','crank'];
  v_dealt jsonb := '[]'::jsonb;
  v_kind text;
  v_slot smallint;
begin
  for v_i in 1..2 loop
    v_kind := v_kinds[game_private.shell_rand(7)+1];
    select n::smallint into v_slot from generate_series(0,5) n
      where not exists(select 1 from game_private.shell_items i where i.lobby_id=p_lobby and i.seat=p_seat and i.slot=n)
      order by n limit 1;
    exit when v_slot is null;
    insert into game_private.shell_items(lobby_id,seat,slot,item) values(p_lobby,p_seat,v_slot,v_kind);
    v_dealt := v_dealt || to_jsonb(v_kind);
  end loop;
  return v_dealt;
end;
$function$;

-- A new load: 2-8 shells, at least one live and one blank, in secret order.
CREATE OR REPLACE FUNCTION game_private.shell_load (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_total integer;
  v_live integer;
  v_load integer;
  v_one jsonb;
  v_two jsonb;
begin
  v_total := 2 + game_private.shell_rand(7);
  v_live := greatest(1, least(v_total-1, round(v_total/2.0)::integer + game_private.shell_rand(3) - 1));
  update game_private.shell_secrets
    set shells=game_private.shell_shuffle(array_fill(true,array[v_live]) || array_fill(false,array[v_total-v_live])),
        xray_seat=null, xray_live=null
    where lobby_id=p_lobby;
  update game_private.shell_matches set load_no=load_no+1, counts_known=true,
    deadline=now()+interval '52 seconds' where lobby_id=p_lobby returning load_no into v_load;
  v_one := game_private.shell_deal(p_lobby,1::smallint);
  v_two := game_private.shell_deal(p_lobby,2::smallint);
  perform game_private.shell_emit(p_lobby,'load',jsonb_build_object('load',v_load,'live',v_live,'blank',v_total-v_live,
    'items',jsonb_build_object('1',v_one,'2',v_two)));
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_round (
  p_lobby   uuid,
  p_starter smallint
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  delete from game_private.shell_items where lobby_id=p_lobby;
  update game_private.shell_matches set health='{4,4}', turn_seat=p_starter, overcharged=false,
    skip_seat=null, tripwire_locked=null where lobby_id=p_lobby;
  perform game_private.shell_emit(p_lobby,'round',jsonb_build_object(
    'round',(select m.round from game_private.shell_matches m where m.lobby_id=p_lobby),'starter',p_starter));
  perform game_private.shell_load(p_lobby);
  update game_private.shell_matches set deadline=now()+interval '55 seconds' where lobby_id=p_lobby;
end;
$function$;

-- Starts (or restarts, for a rematch) the match with the lobby's two members.
CREATE OR REPLACE FUNCTION game_private.shell_start (
  p_lobby uuid
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_arena text;
  v_best smallint;
  v_users uuid[];
  v_starter smallint;
begin
  select s.arena, s.best_of into v_arena, v_best from game_private.shell_settings s where s.lobby_id=p_lobby;
  v_arena := coalesce(v_arena,'random');
  v_best := coalesce(v_best,3);
  if v_arena='random' then v_arena := (array['bunker','casino','ship','saloon'])[game_private.shell_rand(4)+1]; end if;
  select array_agg(m.user_id order by m.seat) into v_users from game_private.memberships m where m.lobby_id=p_lobby;
  if cardinality(v_users) is distinct from 2 then raise exception 'Two players are required.'; end if;
  v_starter := (game_private.shell_rand(2)+1)::smallint;
  delete from game_private.shell_events where lobby_id=p_lobby;
  delete from game_private.shell_items where lobby_id=p_lobby;
  delete from game_private.shell_secrets where lobby_id=p_lobby;
  delete from game_private.shell_matches where lobby_id=p_lobby;
  insert into game_private.shell_matches(lobby_id,status,arena,best_of,turn_seat,seat_users)
    values(p_lobby,'playing',v_arena,v_best,v_starter,v_users);
  insert into game_private.shell_secrets(lobby_id) values(p_lobby);
  perform game_private.shell_emit(p_lobby,'match',jsonb_build_object('arena',v_arena,'best_of',v_best));
  perform game_private.shell_round(p_lobby,v_starter);
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_finish (
  p_lobby   uuid,
  p_winner  smallint,
  p_forfeit boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
  update game_private.shell_matches set status='finished', winner=p_winner, forfeit=p_forfeit, deadline=null,
    rematch='{}', overcharged=false, skip_seat=null, tripwire_locked=null where lobby_id=p_lobby;
  update game_private.shell_secrets set shells='{}', xray_seat=null, xray_live=null where lobby_id=p_lobby;
  delete from game_private.shell_items where lobby_id=p_lobby;
  perform game_private.shell_emit(p_lobby,'match_end',jsonb_build_object('winner',p_winner,'forfeit',p_forfeit,
    'wins',(select to_jsonb(m.wins) from game_private.shell_matches m where m.lobby_id=p_lobby)));
  update game_private.lobbies set status='finished', closed_at=now() where id=p_lobby and status='playing';
  perform game_private.sync_summary(p_lobby);
end;
$function$;

-- Hands the turn to the other seat, consuming a pending Tripwire.
CREATE OR REPLACE FUNCTION game_private.shell_pass (
  p_lobby uuid,
  p_from  smallint
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_next smallint := 3 - p_from;
begin
  if (select m.skip_seat from game_private.shell_matches m where m.lobby_id=p_lobby) = v_next then
    update game_private.shell_matches set skip_seat=null, turn_seat=p_from, tripwire_locked=p_from,
      overcharged=false, deadline=now()+interval '50 seconds' where lobby_id=p_lobby;
    perform game_private.shell_emit(p_lobby,'skip',jsonb_build_object('seat',v_next));
  else
    update game_private.shell_matches set turn_seat=v_next, tripwire_locked=null, overcharged=false,
      deadline=now()+interval '50 seconds' where lobby_id=p_lobby;
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_fire (
  p_lobby   uuid,
  p_seat    smallint,
  p_target  text,
  p_timeout boolean
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_match game_private.shell_matches;
  v_shells boolean[];
  v_live boolean;
  v_target smallint;
  v_damage smallint;
  v_health smallint[];
  v_wins smallint[];
  v_winner smallint;
begin
  select * into strict v_match from game_private.shell_matches where lobby_id=p_lobby;
  select s.shells into strict v_shells from game_private.shell_secrets s where s.lobby_id=p_lobby;
  if coalesce(array_length(v_shells,1),0)=0 then raise exception 'The shotgun is empty.'; end if;
  v_live := v_shells[1];
  update game_private.shell_secrets set shells=v_shells[2:], xray_seat=null, xray_live=null where lobby_id=p_lobby;
  v_target := case when p_target='self' then p_seat else 3-p_seat end;
  v_damage := case when not v_live then 0 when v_match.overcharged then 2 else 1 end;
  v_health := v_match.health;
  v_health[v_target] := greatest(0, v_health[v_target]-v_damage);
  update game_private.shell_matches set health=v_health, overcharged=false where lobby_id=p_lobby;
  perform game_private.shell_emit(p_lobby,'shot',jsonb_build_object('seat',p_seat,'target',p_target,
    'target_seat',v_target,'live',v_live,'damage',v_damage,'health',to_jsonb(v_health),'timeout',p_timeout));
  if v_health[v_target]=0 then
    v_winner := 3 - v_target;
    v_wins := v_match.wins;
    v_wins[v_winner] := v_wins[v_winner] + 1;
    update game_private.shell_matches set wins=v_wins where lobby_id=p_lobby;
    perform game_private.shell_emit(p_lobby,'round_end',jsonb_build_object('round',v_match.round,'winner',v_winner,'wins',to_jsonb(v_wins)));
    if v_wins[v_winner] >= v_match.best_of/2+1 then
      perform game_private.shell_finish(p_lobby,v_winner,false);
    else
      update game_private.shell_matches set round=round+1 where lobby_id=p_lobby;
      -- The loser of a round goes first in the next.
      perform game_private.shell_round(p_lobby,v_target);
    end if;
    return;
  end if;
  if v_live or p_target<>'self' then
    perform game_private.shell_pass(p_lobby,p_seat);
  else
    update game_private.shell_matches set deadline=now()+interval '50 seconds' where lobby_id=p_lobby;
  end if;
  if (select coalesce(array_length(s.shells,1),0) from game_private.shell_secrets s where s.lobby_id=p_lobby)=0 then
    perform game_private.shell_load(p_lobby);
  end if;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_use (
  p_lobby uuid,
  p_seat  smallint,
  p_item  text
)
  RETURNS void
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_match game_private.shell_matches;
  v_secret game_private.shell_secrets;
  v_slot smallint;
  v_data jsonb := '{}'::jsonb;
begin
  select * into strict v_match from game_private.shell_matches where lobby_id=p_lobby;
  select * into strict v_secret from game_private.shell_secrets where lobby_id=p_lobby;
  select i.slot into v_slot from game_private.shell_items i
    where i.lobby_id=p_lobby and i.seat=p_seat and i.item=p_item order by i.slot limit 1;
  if v_slot is null then raise exception 'You do not have that item.' using errcode='22023'; end if;
  if coalesce(array_length(v_secret.shells,1),0)=0 then raise exception 'The shotgun is empty.'; end if;
  case p_item
  when 'xray' then
    update game_private.shell_secrets set xray_seat=p_seat, xray_live=v_secret.shells[1] where lobby_id=p_lobby;
  when 'pry' then
    update game_private.shell_secrets set shells=v_secret.shells[2:], xray_seat=null, xray_live=null where lobby_id=p_lobby;
    v_data := jsonb_build_object('live',v_secret.shells[1]);
  when 'stim' then
    if v_match.health[p_seat] >= 4 then raise exception 'You are already at full health.' using errcode='22023'; end if;
    update game_private.shell_matches set health[p_seat]=health[p_seat]+1 where lobby_id=p_lobby;
    v_data := jsonb_build_object('health',v_match.health[p_seat]+1);
  when 'tripwire' then
    if v_match.skip_seat is not null then raise exception 'A Tripwire is already set.' using errcode='22023'; end if;
    if v_match.tripwire_locked = p_seat then raise exception 'Tripwire cannot be used twice in a row.' using errcode='22023'; end if;
    update game_private.shell_matches set skip_seat=3-p_seat where lobby_id=p_lobby;
  when 'overcharge' then
    if v_match.overcharged then raise exception 'The shotgun is already overcharged.' using errcode='22023'; end if;
    update game_private.shell_matches set overcharged=true where lobby_id=p_lobby;
  when 'polarity' then
    -- The flip is not shown. Only a seat that already X-rayed this shell can deduce it.
    update game_private.shell_secrets set shells[1]=not v_secret.shells[1],
      xray_live=case when xray_seat is null then null else not xray_live end where lobby_id=p_lobby;
    update game_private.shell_matches set counts_known=false where lobby_id=p_lobby;
  when 'crank' then
    update game_private.shell_secrets set shells=game_private.shell_shuffle(v_secret.shells),
      xray_seat=null, xray_live=null where lobby_id=p_lobby;
  else
    raise exception 'Unknown item.' using errcode='22023';
  end case;
  delete from game_private.shell_items where lobby_id=p_lobby and seat=p_seat and slot=v_slot;
  perform game_private.shell_emit(p_lobby,'item',jsonb_build_object('seat',p_seat,'item',p_item) || v_data);
  if (select coalesce(array_length(s.shells,1),0) from game_private.shell_secrets s where s.lobby_id=p_lobby)=0 then
    perform game_private.shell_load(p_lobby);
  end if;
end;
$function$;

-- Enforces an expired turn clock: the server shoots the opponent.
CREATE OR REPLACE FUNCTION game_private.shell_tick (
  p_lobby uuid
)
  RETURNS boolean
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_match game_private.shell_matches;
begin
  select * into v_match from game_private.shell_matches where lobby_id=p_lobby;
  if not found or v_match.status<>'playing' or v_match.deadline is null or v_match.deadline>now() then return false; end if;
  perform game_private.shell_fire(p_lobby,v_match.turn_seat,'opponent',true);
  update game_private.shell_matches set revision=revision+1 where lobby_id=p_lobby;
  return true;
end;
$function$;

-- Safe lobby-level summary for the hub's room snapshot. No secrets.
CREATE OR REPLACE FUNCTION game_private.shell_summary (
  p_lobby uuid
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select jsonb_build_object(
    'arena',coalesce((select s.arena from game_private.shell_settings s where s.lobby_id=p_lobby),'random'),
    'best_of',coalesce((select s.best_of from game_private.shell_settings s where s.lobby_id=p_lobby),3),
    'match',(select jsonb_build_object('match_id',m.match_id,'status',m.status,'arena',m.arena,'best_of',m.best_of,
      'round',m.round,'wins',m.wins,'winner',m.winner,'forfeit',m.forfeit,'rematch',m.rematch,
      'seat',array_position(m.seat_users,auth.uid()))
      from game_private.shell_matches m where m.lobby_id=p_lobby));
$function$;

-- The caller's view. Never contains the shell order; the X-Ray result only for its owner.
CREATE OR REPLACE FUNCTION game_private.shell_view_for (
  p_lobby uuid,
  p_actor uuid,
  p_since integer
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_room game_private.lobbies;
  v_match game_private.shell_matches;
  v_secret game_private.shell_secrets;
  v_you smallint;
  v_live integer;
  v_left integer;
begin
  select * into strict v_room from game_private.lobbies where id=p_lobby;
  select * into v_match from game_private.shell_matches where lobby_id=p_lobby;
  if not found then
    return jsonb_build_object('lobby_id',p_lobby,'lobby_status',v_room.status,'host',v_room.host_id=p_actor,
      'settings',game_private.shell_summary(p_lobby)-'match','match',null,
      'server_time',(extract(epoch from clock_timestamp())*1000)::bigint);
  end if;
  select * into strict v_secret from game_private.shell_secrets where lobby_id=p_lobby;
  v_you := array_position(v_match.seat_users,p_actor)::smallint;
  v_left := coalesce(array_length(v_secret.shells,1),0);
  v_live := (select count(*) from unnest(v_secret.shells) x where x)::integer;
  return jsonb_build_object(
    'lobby_id',p_lobby,'lobby_status',v_room.status,'host',v_room.host_id=p_actor,
    'settings',game_private.shell_summary(p_lobby)-'match',
    'server_time',(extract(epoch from clock_timestamp())*1000)::bigint,
    'match',jsonb_build_object(
      'match_id',v_match.match_id,'revision',v_match.revision,'status',v_match.status,
      'arena',v_match.arena,'best_of',v_match.best_of,'round',v_match.round,
      'wins',to_jsonb(v_match.wins),'health',to_jsonb(v_match.health),
      'turn_seat',v_match.turn_seat,'you',v_you,
      'deadline',case when v_match.deadline is null then null else (extract(epoch from v_match.deadline)*1000)::bigint end,
      'names',(select jsonb_agg(coalesce((select m.display_name from game_private.memberships m where m.lobby_id=p_lobby and m.user_id=u.id),'Guest') order by u.n)
        from unnest(v_match.seat_users) with ordinality u(id,n)),
      'connected',(select jsonb_agg(exists(select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=u.id and c.expires_at>now())
        order by u.n) from unnest(v_match.seat_users) with ordinality u(id,n)),
      'items',jsonb_build_object(
        '1',coalesce((select jsonb_agg(i.item order by i.slot) from game_private.shell_items i where i.lobby_id=p_lobby and i.seat=1),'[]'::jsonb),
        '2',coalesce((select jsonb_agg(i.item order by i.slot) from game_private.shell_items i where i.lobby_id=p_lobby and i.seat=2),'[]'::jsonb)),
      'shells_left',v_left,
      'counts',case when v_match.counts_known then jsonb_build_object('live',v_live,'blank',v_left-v_live) else null end,
      'load',v_match.load_no,
      'overcharged',v_match.overcharged,'skip_seat',v_match.skip_seat,'tripwire_locked',v_match.tripwire_locked,
      'winner',v_match.winner,'forfeit',v_match.forfeit,'rematch',to_jsonb(v_match.rematch),
      'xray',case when v_you is not null and v_secret.xray_seat=v_you then to_jsonb(v_secret.xray_live) else null end,
      'last_seq',v_match.event_seq,
      'events',coalesce((select jsonb_agg(jsonb_build_object('seq',e.seq,'kind',e.kind,'data',e.data) order by e.seq)
        from (select * from game_private.shell_events e where e.lobby_id=p_lobby and e.seq>coalesce(p_since,0)
              order by e.seq limit 64) e),'[]'::jsonb)));
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_view (
  p_lobby uuid,
  p_since integer
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_actor uuid := game_private.valid_actor();
  v_room game_private.lobbies;
begin
  if v_actor is null then raise exception 'Your session ended. Sign in again.' using errcode='PT401'; end if;
  perform game_private.consume_budget(v_actor);
  select * into v_room from game_private.lobbies where id=p_lobby for update;
  if not found or v_room.game_id<>'last-shell' then raise exception 'Lobby not found.' using errcode='P0002'; end if;
  if not exists(select 1 from game_private.memberships m where m.lobby_id=p_lobby and m.user_id=v_actor) then
    raise exception 'You are not a member of this lobby.' using errcode='42501';
  end if;
  if v_room.status='playing' then perform game_private.shell_tick(p_lobby); end if;
  return game_private.shell_view_for(p_lobby,v_actor,p_since);
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.shell_action (
  p_lobby    uuid,
  p_match    uuid,
  p_revision integer,
  p_action   text,
  p_item     text,
  p_target   text,
  p_since    integer
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  v_actor uuid := game_private.valid_actor();
  v_room game_private.lobbies;
  v_match game_private.shell_matches;
  v_seat smallint;
  v_best smallint;
begin
  if v_actor is null then raise exception 'Your session ended. Sign in again.' using errcode='PT401'; end if;
  if p_action is null or p_action not in ('configure','use_item','shoot') then
    raise exception 'Unknown action.' using errcode='22023';
  end if;
  perform game_private.consume_budget(v_actor);
  select * into v_room from game_private.lobbies where id=p_lobby for update;
  if not found or v_room.game_id<>'last-shell' then raise exception 'Lobby not found.' using errcode='P0002'; end if;
  if not exists(select 1 from game_private.memberships m where m.lobby_id=p_lobby and m.user_id=v_actor) then
    raise exception 'You are not a member of this lobby.' using errcode='42501';
  end if;
  if p_action='configure' then
    if v_room.host_id<>v_actor then raise exception 'Only the host can change match settings.' using errcode='42501'; end if;
    if v_room.status<>'waiting' then raise exception 'Settings lock when the match starts.' using errcode='55000'; end if;
    if p_item is null or p_item not in ('bunker','casino','ship','saloon','random') then
      raise exception 'Unknown arena.' using errcode='22023';
    end if;
    v_best := case p_target when '1' then 1 when '3' then 3 when '5' then 5 else null end;
    if v_best is null then raise exception 'Choose 1, 3 or 5 rounds.' using errcode='22023'; end if;
    insert into game_private.shell_settings(lobby_id,arena,best_of) values(p_lobby,p_item,v_best)
      on conflict(lobby_id) do update set arena=excluded.arena, best_of=excluded.best_of;
    return game_private.shell_view_for(p_lobby,v_actor,p_since);
  end if;
  if not (select g.playable from public.game_catalog g where g.id='last-shell') then
    raise exception 'Last Shell is not enabled.' using errcode='55000';
  end if;
  if not exists(select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=v_actor and c.expires_at>now()) then
    raise exception 'Your seat is not connected. Reopen the lobby.' using errcode='42501';
  end if;
  if v_room.status='playing' then perform game_private.shell_tick(p_lobby); end if;
  select * into v_match from game_private.shell_matches where lobby_id=p_lobby;
  if not found or v_room.status<>'playing' or v_match.status<>'playing'
     or p_match is distinct from v_match.match_id or p_revision is distinct from v_match.revision then
    -- Stale request: never replay it; return the fresh view instead.
    return game_private.shell_view_for(p_lobby,v_actor,p_since) || jsonb_build_object('stale',true);
  end if;
  v_seat := array_position(v_match.seat_users,v_actor)::smallint;
  if v_seat is null or v_seat<>v_match.turn_seat then raise exception 'It is not your turn.' using errcode='55000'; end if;
  if p_action='use_item' then
    perform game_private.shell_use(p_lobby,v_seat,p_item);
  else
    if p_target is null or p_target not in ('self','opponent') then raise exception 'Choose a target.' using errcode='22023'; end if;
    perform game_private.shell_fire(p_lobby,v_seat,p_target,false);
  end if;
  update game_private.shell_matches set revision=revision+1 where lobby_id=p_lobby;
  return game_private.shell_view_for(p_lobby,v_actor,p_since);
end;
$function$;

-- Hub room adapter: start, forfeit on leave or lost lease, rematch, snapshot.
CREATE OR REPLACE FUNCTION game_private.last_shell_room_adapter (
  p_event    text,
  p_lobby    uuid,
  p_actor    uuid,
  p_round    integer,
  p_playable boolean
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  v_room game_private.lobbies;
  v_match game_private.shell_matches;
  v_seat smallint;
  v_gone smallint[];
begin
  if p_event='snapshot' then
    return jsonb_build_object('last_shell',game_private.shell_summary(p_lobby));
  end if;
  if p_event not in ('start','leave','prune','rematch','cancel_rematch') then return null; end if;
  select * into strict v_room from game_private.lobbies where id=p_lobby;
  select * into v_match from game_private.shell_matches where lobby_id=p_lobby;
  if p_event='start' then
    if not p_playable then raise exception 'Last Shell is not enabled.'; end if;
    if v_room.status='playing' then return to_jsonb(p_lobby); end if;
    if v_room.status<>'waiting' then raise exception 'The room has ended.'; end if;
    if (select count(*) from game_private.memberships m where m.lobby_id=p_lobby)<>2
      or (select count(*) from game_private.memberships m where m.lobby_id=p_lobby and exists
        (select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=m.user_id and c.expires_at>now()))<>2 then
      raise exception 'Two connected players are required.';
    end if;
    update game_private.lobbies set status='playing' where id=p_lobby;
    perform game_private.shell_start(p_lobby);
    perform game_private.sync_summary(p_lobby);
    return to_jsonb(p_lobby);
  elsif p_event in ('rematch','cancel_rematch') then
    if p_round is null then raise exception 'Round required.' using errcode='22023'; end if;
    if p_round<v_room.round then return game_private.room_snapshot(p_lobby); end if;
    if p_round<>v_room.round or v_room.status<>'finished' or v_match.lobby_id is null then
      raise exception 'This match cannot be restarted.';
    end if;
    v_seat := array_position(v_match.seat_users,p_actor)::smallint;
    if v_seat is null then raise exception 'This match cannot be restarted.'; end if;
    if p_event='cancel_rematch' then
      update game_private.shell_matches set rematch=array_remove(rematch,v_seat) where lobby_id=p_lobby;
    else
      if (select count(*) from game_private.memberships m where m.lobby_id=p_lobby and m.user_id=any(v_match.seat_users) and exists
        (select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=m.user_id and c.expires_at>now()))<>2 then
        raise exception 'Two connected players are required.';
      end if;
      update game_private.shell_matches set rematch=case when v_seat=any(rematch) then rematch else rematch||v_seat end
        where lobby_id=p_lobby;
      if (select cardinality(m.rematch) from game_private.shell_matches m where m.lobby_id=p_lobby)=2 then
        update game_private.lobbies set status='playing', round=round+1, closed_at=null, reason=null where id=p_lobby;
        perform game_private.shell_start(p_lobby);
        perform game_private.sync_summary(p_lobby);
      end if;
    end if;
    return game_private.room_snapshot(p_lobby);
  elsif p_event='leave' then
    -- Leaving a running match forfeits it.
    if v_room.status='playing' and v_match.status='playing' then
      v_seat := array_position(v_match.seat_users,p_actor)::smallint;
      if v_seat is not null then perform game_private.shell_finish(p_lobby,(3-v_seat)::smallint,true); end if;
      delete from game_private.memberships where lobby_id=p_lobby and user_id=p_actor;
      perform game_private.sync_summary(p_lobby);
      return 'true'::jsonb;
    end if;
    return null;
  end if;
  -- prune (prune_lobby holds the room lock and syncs the summary afterwards)
  if v_room.status<>'playing' or v_match.lobby_id is null then return null; end if;
  delete from game_private.connections where lobby_id=p_lobby and expires_at<=now();
  select array_agg(n::smallint order by n) into v_gone from generate_series(1,2) n
    where not exists(select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=v_match.seat_users[n]);
  if cardinality(v_gone)=2 then
    perform game_private.close_lobby(p_lobby,'Both players disconnected.');
  elsif cardinality(v_gone)=1 then
    -- A player whose 90-second lease expired forfeits.
    perform game_private.shell_finish(p_lobby,(3-v_gone[1])::smallint,true);
  else
    perform game_private.shell_tick(p_lobby);
  end if;
  return 'true'::jsonb;
end;
$function$;

-- dispatch_room_game from 20261215013538_embedded_multiplayer_games plus Last Shell.
-- Every existing branch is kept unchanged.
CREATE OR REPLACE FUNCTION game_private.dispatch_room_game (
  p_game     text,
  p_event    text,
  p_lobby    uuid    DEFAULT NULL::uuid,
  p_actor    uuid    DEFAULT NULL::uuid,
  p_round    integer DEFAULT NULL::integer,
  p_legacy   boolean DEFAULT false,
  p_playable boolean DEFAULT false,
  p_snapshot jsonb   DEFAULT NULL::jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
begin
 case p_game
 when 'tic-tac-toe' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.tic_tac_toe_room_adapter(p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
 when 'relay-room' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.relay_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'cs-web' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.cs_web_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'prop-hunt', 'sniper-duels' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.embedded_game_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'last-shell' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.last_shell_room_adapter(p_event,p_lobby,p_actor,p_round,p_playable);
 when 'poker' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.poker_room_adapter(p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
 else
  return null;
 end case;
end;
$function$;

CREATE OR REPLACE FUNCTION public.shell_view (
  p_lobby uuid,
  p_since integer DEFAULT 0
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select game_private.shell_view(p_lobby,p_since);
$function$;

CREATE OR REPLACE FUNCTION public.shell_action (
  p_lobby    uuid,
  p_match    uuid,
  p_revision integer,
  p_action   text,
  p_item     text    DEFAULT NULL::text,
  p_target   text    DEFAULT NULL::text,
  p_since    integer DEFAULT 0
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select game_private.shell_action(p_lobby,p_match,p_revision,p_action,p_item,p_target,p_since);
$function$;

ALTER TABLE "game_private"."shell_settings"
  ADD CONSTRAINT "shell_settings_lobby_id_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.lobbies(id) ON DELETE CASCADE;
ALTER TABLE "game_private"."shell_matches"
  ADD CONSTRAINT "shell_matches_lobby_id_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.lobbies(id) ON DELETE CASCADE;
ALTER TABLE "game_private"."shell_secrets"
  ADD CONSTRAINT "shell_secrets_lobby_id_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.shell_matches(lobby_id) ON DELETE CASCADE;
ALTER TABLE "game_private"."shell_items"
  ADD CONSTRAINT "shell_items_lobby_id_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.shell_matches(lobby_id) ON DELETE CASCADE;
ALTER TABLE "game_private"."shell_events"
  ADD CONSTRAINT "shell_events_lobby_id_fkey" FOREIGN KEY (lobby_id) REFERENCES game_private.shell_matches(lobby_id) ON DELETE CASCADE;

REVOKE ALL ON game_private.shell_settings FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.shell_matches  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.shell_secrets  FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.shell_items    FROM PUBLIC, anon, authenticated;
REVOKE ALL ON game_private.shell_events   FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION "game_private"."shell_rand"(integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_shuffle"(boolean[]) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_emit"(uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_deal"(uuid, smallint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_load"(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_round"(uuid, smallint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_start"(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_finish"(uuid, smallint, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_pass"(uuid, smallint) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_fire"(uuid, smallint, text, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_use"(uuid, smallint, text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_tick"(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_summary"(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_view_for"(uuid, uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."last_shell_room_adapter"(text, uuid, uuid, integer, boolean) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."dispatch_room_game"(text, text, uuid, uuid, integer, boolean, boolean, jsonb) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION "game_private"."shell_view"(uuid, integer) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION "game_private"."shell_action"(uuid, uuid, integer, text, text, text, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION "game_private"."shell_view"(uuid, integer) TO "authenticated";
GRANT EXECUTE ON FUNCTION "game_private"."shell_action"(uuid, uuid, integer, text, text, text, integer) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."shell_view"(uuid, integer) FROM PUBLIC, "anon";
REVOKE ALL ON FUNCTION "public"."shell_action"(uuid, uuid, integer, text, text, text, integer) FROM PUBLIC, "anon";
GRANT EXECUTE ON FUNCTION "public"."shell_view"(uuid, integer) TO "authenticated";
GRANT EXECUTE ON FUNCTION "public"."shell_action"(uuid, uuid, integer, text, text, text, integer) TO "authenticated";
GRANT EXECUTE ON FUNCTION "public"."shell_view"(uuid, integer) TO "service_role";
GRANT EXECUTE ON FUNCTION "public"."shell_action"(uuid, uuid, integer, text, text, text, integer) TO "service_role";

NOTIFY pgrst,'reload schema';
COMMIT;
