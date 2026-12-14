BEGIN;

-- Prop Hunt: 2-6 players, the lobby creator's browser runs the match.
-- Stays playable=false until the game is released.
INSERT INTO public.game_catalog(id,name,min_players,capacity,playable,contract_version,launch_path)
VALUES ('prop-hunt','Prop Hunt',2,6,false,2,'/prop-hunt/');

SET local check_function_bodies = off;

-- The latest connection setup message from user_id to peer_id. The host keeps
-- one slot per guest; each guest keeps one slot for the host.
CREATE TABLE "game_private"."prop_hunt_signals" (
  "lobby_id" uuid  NOT NULL,
  "user_id"  uuid  NOT NULL,
  "peer_id"  uuid  NOT NULL,
  "message"  jsonb NOT NULL,
  CONSTRAINT "prop_hunt_signals_pkey" PRIMARY KEY (lobby_id, user_id, peer_id)
);

ALTER TABLE "game_private"."prop_hunt_signals"
  ENABLE ROW LEVEL SECURITY;

-- Host leaving closes the room. A guest leaving or timing out frees only that
-- seat, including during a match: the shared prune would otherwise close a
-- playing room as soon as any member lost its connection.
CREATE OR REPLACE FUNCTION game_private.prop_hunt_room_adapter (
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
  if event not in ('start','leave','prune','rematch','cancel_rematch') then return null; end if;
  select * into strict room from game_private.lobbies where id=lobby;
  if event='start' then
    if not playable then raise exception 'Prop Hunt is not enabled.'; end if;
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
    raise exception 'Start another match from the game, or create a new lobby.';
  elsif room.status not in ('waiting','playing') then
    return null;
  elsif event='leave' then
    if room.host_id=actor then perform game_private.close_lobby(lobby,'The host left the lobby.'); end if;
    delete from game_private.memberships where lobby_id=lobby and user_id=actor;
    perform game_private.sync_summary(lobby);
    return 'true'::jsonb;
  end if;
  -- prune (prune_lobby holds the room lock and syncs the summary afterwards)
  delete from game_private.connections where lobby_id=lobby and expires_at<=now();
  if not exists(select 1 from game_private.connections where lobby_id=lobby and user_id=room.host_id) then
    perform game_private.close_lobby(lobby,'The host disconnected.');
  else
    delete from game_private.memberships m where m.lobby_id=lobby and m.user_id<>room.host_id
      and not exists(select 1 from game_private.connections c where c.lobby_id=lobby and c.user_id=m.user_id);
  end if;
  return 'true'::jsonb;
end;
$function$;

-- Store a setup message for one peer and return the messages addressed to the
-- caller as {sender_user_id: message}. A guest may only write to the host and
-- reads only the host's message to itself; the host writes to one guest at a
-- time and reads every guest's message to it in one call.
CREATE OR REPLACE FUNCTION game_private.prop_hunt_signal (
  p_lobby   uuid,
  p_peer    uuid,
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
    where l.id=p_lobby and l.game_id='prop-hunt' and l.status='playing' and g.playable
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
    if p_peer is null or p_peer=actor
      or (actor<>host and p_peer<>host)
      or not exists(select 1 from game_private.memberships m where m.lobby_id=p_lobby and m.user_id=p_peer)
      or jsonb_typeof(p_message)<>'object' or octet_length(p_message::text)>24000
      or coalesce(p_message->>'from','') !~ '^[0-9a-f-]{36}$'
      or (actor=host and coalesce(kind,'') not in ('offer','relay'))
      or (actor<>host and coalesce(kind,'') not in ('ready','answer','relay-ready'))
      or (kind<>'ready' and (coalesce(p_message->>'to','') !~ '^[0-9a-f-]{36}$'
          or (kind in ('offer','answer') and (jsonb_typeof(p_message->'sdp') is distinct from 'string'
          or length(p_message->>'sdp')=0))))
    then raise exception 'Invalid connection setup message.' using errcode='22023';
    end if;
    insert into game_private.prop_hunt_signals(lobby_id,user_id,peer_id,message)
      values(p_lobby,actor,p_peer,p_message)
      on conflict(lobby_id,user_id,peer_id) do update set message=excluded.message;
  end if;
  return coalesce((select jsonb_object_agg(s.user_id::text,s.message) from game_private.prop_hunt_signals s
    where s.lobby_id=p_lobby and s.peer_id=actor
    and exists(select 1 from game_private.connections c where c.lobby_id=p_lobby
               and c.user_id=s.user_id and c.expires_at>now())),'{}'::jsonb);
end;
$function$;

-- Realtime relay lanes, one per sender:
--   prop-hunt:<lobby>:<round>:host           the host publishes; every member reads
--   prop-hunt:<lobby>:<round>:peer:<user id>  that guest publishes; the host and that guest read
-- (a guest joins its own lane to publish on it).
CREATE OR REPLACE FUNCTION game_private.prop_hunt_relay_allowed (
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
      and l.game_id='prop-hunt' and l.status='playing' and g.playable
      and exists(select 1 from game_private.connections c where c.lobby_id=l.id
                 and c.user_id=m.user_id and c.expires_at>now())
      and (topic='prop-hunt:'||l.id||':'||l.round||':host' and (not publishing or l.host_id=m.user_id)
        or topic='prop-hunt:'||l.id||':'||l.round||':peer:'||m.user_id and l.host_id<>m.user_id
        or (not publishing and l.host_id=m.user_id and exists(
             select 1 from game_private.memberships o where o.lobby_id=l.id and o.user_id<>l.host_id
             and topic='prop-hunt:'||l.id||':'||l.round||':peer:'||o.user_id)))
  );
$function$;

-- Newest dispatch_room_game (from 20261121160136_cs_web_rooms) plus Prop Hunt.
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
 when 'prop-hunt' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.prop_hunt_room_adapter(p_event,p_lobby,p_actor,p_playable);
 when 'poker' then
  if p_event='supported' then return 'true'::jsonb; end if;
  return game_private.poker_room_adapter(p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
 else
  return null;
 end case;
end;
$function$;

CREATE OR REPLACE FUNCTION public.prop_hunt_signal (
  p_lobby   uuid,
  p_peer    uuid  DEFAULT NULL::uuid,
  p_message jsonb DEFAULT NULL::jsonb
)
  RETURNS jsonb
  LANGUAGE sql
  SET search_path TO ''
  AS $function$
  select game_private.prop_hunt_signal(p_lobby,p_peer,p_message);
$function$;

REVOKE ALL ON FUNCTION "public"."prop_hunt_signal"(uuid, uuid, jsonb) FROM PUBLIC, "anon";

ALTER TABLE "game_private"."prop_hunt_signals"
  ADD CONSTRAINT "prop_hunt_signals_lobby_id_user_id_fkey" FOREIGN KEY (lobby_id, user_id) REFERENCES game_private.memberships(lobby_id, user_id) ON DELETE CASCADE;

ALTER TABLE "game_private"."prop_hunt_signals"
  ADD CONSTRAINT "prop_hunt_signals_lobby_id_peer_id_fkey" FOREIGN KEY (lobby_id, peer_id) REFERENCES game_private.memberships(lobby_id, user_id) ON DELETE CASCADE;

REVOKE ALL ON FUNCTION "game_private"."prop_hunt_room_adapter"(text, uuid, uuid, boolean) FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION "game_private"."prop_hunt_signal"(uuid, uuid, jsonb) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION "game_private"."prop_hunt_signal"(uuid, uuid, jsonb) TO "authenticated";

GRANT EXECUTE ON FUNCTION "public"."prop_hunt_signal"(uuid, uuid, jsonb) TO "authenticated";

REVOKE ALL ON FUNCTION "public"."prop_hunt_signal"(uuid, uuid, jsonb) FROM "postgres";

GRANT EXECUTE ON FUNCTION "public"."prop_hunt_signal"(uuid, uuid, jsonb) TO "postgres";

GRANT EXECUTE ON FUNCTION "public"."prop_hunt_signal"(uuid, uuid, jsonb) TO "service_role";

REVOKE ALL ON FUNCTION "game_private"."prop_hunt_relay_allowed"(text, boolean) FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION "game_private"."prop_hunt_relay_allowed"(text, boolean) TO "authenticated";

REVOKE ALL ON game_private.prop_hunt_signals FROM PUBLIC, anon, authenticated;

create policy "Read active Prop Hunt relay lanes" on realtime.messages
for select to authenticated using (
  extension='broadcast' and (select game_private.prop_hunt_relay_allowed(realtime.topic(),false))
);
create policy "Publish own Prop Hunt relay lane" on realtime.messages
for insert to authenticated with check (
  extension='broadcast' and (select game_private.prop_hunt_relay_allowed(realtime.topic(),true))
);

NOTIFY pgrst,'reload schema';
COMMIT;
