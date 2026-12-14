-- Sniper Duels: a 2–4 player room game run in an iframe, like Counter-Attack Web (the host
-- can add computer players inside the game). The room creator's browser runs the match. The
-- hub only seats the players, passes WebRTC connection setup between the host and each guest
-- through sniper_duels_signal, and relays match packets on private Realtime topics when a
-- direct connection fails: sniper-duels:<lobby>:<round>:host (the host publishes, everyone
-- reads) and :peer:<user> (that guest publishes, the host reads). The host leaving closes
-- the room; a guest leaving a running match only gives up their seat, unless fewer than two
-- players would be left. Listed as not playable until it is enabled.
BEGIN;

INSERT INTO public.game_catalog(id,name,min_players,capacity,playable,contract_version,launch_path)
VALUES ('sniper-duels','Sniper Duels',2,4,false,2,'/sniper-duels/');

SET local check_function_bodies = off;

-- One row per sender and recipient connection (`to`, or 'ready' for a guest's announcement),
-- so the host's setup for one guest does not overwrite another's. Each sender keeps its 8 newest.
CREATE TABLE "game_private"."sniper_duels_signals" (
  "lobby_id"   uuid        NOT NULL,
  "user_id"    uuid        NOT NULL,
  "slot"       text        NOT NULL,
  "message"    jsonb       NOT NULL,
  "updated_at" timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT "sniper_duels_signals_pkey" PRIMARY KEY (lobby_id, user_id, slot)
);

ALTER TABLE "game_private"."sniper_duels_signals"
  ENABLE ROW LEVEL SECURITY;

CREATE OR REPLACE FUNCTION game_private.sniper_duels_room_adapter (
  event    text,
  lobby    uuid,
  actor    uuid,
  playable boolean
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SET search_path TO ''
  AS $function$
declare
  room game_private.lobbies;
begin
  if event not in ('start','leave','rematch','cancel_rematch') then return null; end if;
  select * into strict room from game_private.lobbies where id=lobby;
  if event='start' then
    if not playable then raise exception 'Sniper Duels is not enabled.'; end if;
    if room.status='playing' then return to_jsonb(lobby); end if;
    if room.status<>'waiting' then raise exception 'The room has ended.'; end if;
    if (select count(*) from game_private.memberships m where m.lobby_id=lobby and exists
        (select 1 from game_private.connections c where c.lobby_id=lobby
         and c.user_id=m.user_id and c.expires_at>now()))<2 then
      raise exception 'At least two connected players are required.';
    end if;
    update game_private.lobbies set status='playing' where id=lobby;
    perform game_private.sync_summary(lobby);
    return to_jsonb(lobby);
  elsif event in ('rematch','cancel_rematch') then
    -- Rematches happen inside the game; a new lobby is needed only after leaving.
    raise exception 'Create a new lobby for another match.';
  elsif room.status in ('waiting','playing') and room.host_id=actor then
    perform game_private.close_lobby(lobby,'The host left the room.');
    delete from game_private.memberships where lobby_id=lobby;
    perform game_private.sync_summary(lobby);
    return 'true'::jsonb;
  elsif room.status='playing' then
    if (select count(*) from game_private.memberships m where m.lobby_id=lobby and m.user_id<>actor)<2 then
      perform game_private.close_lobby(lobby,'Too few players are left.');
      delete from game_private.memberships where lobby_id=lobby;
    else
      -- The others play on; this player's signals go with the seat.
      delete from game_private.memberships where lobby_id=lobby and user_id=actor;
    end if;
    perform game_private.sync_summary(lobby);
    return 'true'::jsonb;
  end if;
  return null;
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.sniper_duels_signal (
  p_lobby   uuid,
  p_message jsonb
)
  RETURNS jsonb
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
declare
  actor uuid:=game_private.valid_actor();
  host uuid;
  kind text;
begin
  if actor is null then raise exception 'Your session ended. Sign in again.' using errcode='PT401'; end if;
  perform game_private.consume_budget(actor);
  select l.host_id into host from game_private.lobbies l
    join public.game_catalog g on g.id=l.game_id
    where l.id=p_lobby and l.game_id='sniper-duels' and l.status='playing' and g.playable
    for share of l;
  if not found or not exists(
    select 1 from game_private.memberships m where m.lobby_id=p_lobby and m.user_id=actor
    and exists(select 1 from game_private.connections c where c.lobby_id=p_lobby
               and c.user_id=actor and c.expires_at>now())
  ) then
    raise exception 'An active room seat is required.' using errcode='42501';
  end if;
  if p_message is not null then
    kind:=p_message->>'kind';
    if jsonb_typeof(p_message)<>'object' or octet_length(p_message::text)>24000
      or coalesce(p_message->>'from','') !~ '^[0-9a-f-]{36}$'
      or (actor=host and coalesce(kind,'') not in ('offer','relay'))
      or (actor<>host and coalesce(kind,'') not in ('ready','answer','relay-ready'))
      or (kind<>'ready' and (coalesce(p_message->>'to','') !~ '^[0-9a-f-]{36}$'
          or (kind in ('offer','answer') and (jsonb_typeof(p_message->'sdp') is distinct from 'string'
          or length(p_message->>'sdp')=0))))
    then raise exception 'Invalid connection setup message.' using errcode='22023';
    end if;
    insert into game_private.sniper_duels_signals(lobby_id,user_id,slot,message,updated_at)
      values(p_lobby,actor,coalesce(p_message->>'to','ready'),p_message,clock_timestamp())
      on conflict(lobby_id,user_id,slot) do update set message=excluded.message,updated_at=excluded.updated_at;
    delete from game_private.sniper_duels_signals s where s.lobby_id=p_lobby and s.user_id=actor
      and s.slot not in (select k.slot from game_private.sniper_duels_signals k
        where k.lobby_id=p_lobby and k.user_id=actor order by k.updated_at desc limit 8);
  end if;
  -- The host sees every guest's setup; a guest sees only the host's (each guest's game keeps
  -- what is addressed to its own connection).
  return (select coalesce(jsonb_agg(jsonb_build_object('user',s.user_id,'message',s.message) order by s.updated_at),'[]'::jsonb)
    from game_private.sniper_duels_signals s
    where s.lobby_id=p_lobby and s.user_id<>actor and (actor=host or s.user_id=host)
    and exists(select 1 from game_private.connections c where c.lobby_id=p_lobby
               and c.user_id=s.user_id and c.expires_at>now()));
end;
$function$;

CREATE OR REPLACE FUNCTION game_private.sniper_duels_relay_allowed (
  topic      text,
  publishing boolean
)
  RETURNS boolean
  LANGUAGE sql
  STABLE
  SECURITY DEFINER
  SET search_path TO ''
  AS $function$
  select exists (
    select 1 from game_private.memberships m
    join game_private.lobbies l on l.id=m.lobby_id
    join public.game_catalog g on g.id=l.game_id
    where m.user_id=(select game_private.valid_actor())
      and l.game_id='sniper-duels' and l.status='playing' and g.playable
      and exists(select 1 from game_private.connections c where c.lobby_id=l.id
                 and c.user_id=m.user_id and c.expires_at>now())
      and (topic='sniper-duels:'||l.id||':'||l.round||':host' and (not publishing or l.host_id=m.user_id)
        -- A guest's own lane.
        or topic='sniper-duels:'||l.id||':'||l.round||':peer:'||m.user_id and l.host_id<>m.user_id
        -- The host reads every guest's lane.
        or not publishing and l.host_id=m.user_id and exists(select 1 from game_private.memberships g
           where g.lobby_id=l.id and g.user_id<>l.host_id
           and topic='sniper-duels:'||l.id||':'||l.round||':peer:'||g.user_id))
  );
$function$;

-- Newest dispatch_room_game (from 20261121160136_cs_web_rooms) with every existing branch kept,
-- plus Sniper Duels. If another game's migration (such as Prop Hunt) redefines this function
-- and lands first, add its branch here too before merging.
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
 when 'poker' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.poker_room_adapter(p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
 when 'sniper-duels' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.sniper_duels_room_adapter(p_event,p_lobby,p_actor,p_playable);
 else
  return null;
 end case;
end;
$function$;

CREATE OR REPLACE FUNCTION public.sniper_duels_signal (
  p_lobby   uuid,
  p_message jsonb DEFAULT NULL::jsonb
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select game_private.sniper_duels_signal(p_lobby,p_message);
$function$;

REVOKE ALL ON FUNCTION "public"."sniper_duels_signal"(uuid, jsonb) FROM PUBLIC, "anon";

ALTER TABLE "game_private"."sniper_duels_signals"
  ADD CONSTRAINT "sniper_duels_signals_lobby_id_user_id_fkey" FOREIGN KEY (lobby_id, user_id) REFERENCES game_private.memberships(lobby_id, user_id) ON DELETE CASCADE;

REVOKE ALL ON FUNCTION "game_private"."sniper_duels_room_adapter"(text, uuid, uuid, boolean) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION "game_private"."sniper_duels_signal"(uuid, jsonb) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION "game_private"."sniper_duels_signal"(uuid, jsonb) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."sniper_duels_signal"(uuid, jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."sniper_duels_signal"(uuid, jsonb) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."sniper_duels_signal"(uuid, jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."sniper_duels_signal"(uuid, jsonb) TO "service_role";

REVOKE ALL ON game_private.sniper_duels_signals FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION "game_private"."sniper_duels_relay_allowed"(text, boolean) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION "game_private"."sniper_duels_relay_allowed"(text, boolean) TO "authenticated";

create policy "Read active Sniper Duels relay lanes" on realtime.messages
for select to authenticated using (
  extension='broadcast' and (select game_private.sniper_duels_relay_allowed(realtime.topic(),false))
);
create policy "Publish own Sniper Duels relay lane" on realtime.messages
for insert to authenticated with check (
  extension='broadcast' and (select game_private.sniper_duels_relay_allowed(realtime.topic(),true))
);

NOTIFY pgrst,'reload schema';
COMMIT;
