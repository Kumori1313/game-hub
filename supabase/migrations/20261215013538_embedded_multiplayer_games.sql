begin;

insert into public.game_catalog (id, name, min_players, capacity, playable, contract_version, launch_path)
values
  ('prop-hunt', 'Prop Hunt', 2, 6, false, 2, '/prop-hunt/'),
  ('sniper-duels', 'Sniper Duels', 2, 4, false, 2, '/sniper-duels/');

create table game_private.embedded_game_signals (
  lobby_id uuid not null,
  sender uuid not null,
  recipient uuid not null,
  message jsonb not null,
  primary key (lobby_id, sender, recipient),
  foreign key (lobby_id, sender) references game_private.memberships (lobby_id, user_id) on delete cascade,
  foreign key (lobby_id, recipient) references game_private.memberships (lobby_id, user_id) on delete cascade,
  check (sender <> recipient)
);

alter table game_private.embedded_game_signals enable row level security;
revoke all on game_private.embedded_game_signals from public, anon, authenticated;

create function game_private.embedded_game_room_adapter(
  event text, lobby uuid, actor uuid, playable boolean
) returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  room game_private.lobbies;
  minimum integer;
  remaining integer;
  reason text;
begin
  if event not in ('start', 'rematch', 'cancel_rematch', 'leave', 'prune') then return null; end if;
  select * into strict room from game_private.lobbies where id = lobby;
  select min_players into strict minimum from public.game_catalog where id = room.game_id;

  if event = 'start' then
    if not playable then raise exception 'This game is not enabled.'; end if;
    if room.status = 'playing' then return to_jsonb(lobby); end if;
    if room.status <> 'waiting' then raise exception 'The room has ended.'; end if;
    if (select count(*) from game_private.memberships m where m.lobby_id = lobby
        and exists (select 1 from game_private.connections c where c.lobby_id = lobby
          and c.user_id = m.user_id and c.expires_at > now())) < minimum then
      raise exception 'At least % connected players are required.', minimum;
    end if;
    update game_private.lobbies set status = 'playing' where id = lobby;
    perform game_private.sync_summary(lobby);
    return to_jsonb(lobby);
  elsif event in ('rematch', 'cancel_rematch') then
    raise exception 'Create a new lobby for another match.';
  end if;

  if event = 'leave' then
    delete from game_private.memberships where lobby_id = lobby and user_id = actor;
    if room.status in ('waiting', 'playing') and actor = room.host_id then
      reason := 'The host left.';
    end if;
  else
    delete from game_private.connections where lobby_id = lobby and expires_at <= now();
    if not exists (select 1 from game_private.connections where lobby_id = lobby and user_id = room.host_id) then
      reason := 'The host disconnected.';
    else
      delete from game_private.memberships m where m.lobby_id = lobby and m.user_id <> room.host_id
        and not exists (select 1 from game_private.connections c where c.lobby_id = lobby and c.user_id = m.user_id);
    end if;
  end if;

  if reason is null and room.game_id = 'sniper-duels' and room.status = 'playing' then
    select count(*) into remaining from game_private.memberships where lobby_id = lobby;
    if remaining < minimum then reason := 'The lobby has too few players to continue.'; end if;
  end if;
  if reason is not null then
    perform game_private.close_lobby(lobby, reason);
    delete from game_private.embedded_game_signals where lobby_id = lobby;
  end if;
  if event = 'leave' then perform game_private.sync_summary(lobby); end if;
  return 'true'::jsonb;
end;
$$;

revoke all on function game_private.embedded_game_room_adapter(text, uuid, uuid, boolean) from public, anon, authenticated;

create or replace function game_private.dispatch_room_game(
  p_game text,
  p_event text,
  p_lobby uuid default null,
  p_actor uuid default null,
  p_round integer default null,
  p_legacy boolean default false,
  p_playable boolean default false,
  p_snapshot jsonb default null
) returns jsonb
language plpgsql
set search_path = ''
as $$
begin
  case p_game
  when 'tic-tac-toe' then
    if p_event = 'supported' then return 'true'::jsonb; end if;
    return game_private.tic_tac_toe_room_adapter(p_event, p_lobby, p_actor, p_round, p_legacy, p_playable, p_snapshot);
  when 'relay-room' then
    if p_event = 'supported' then return 'true'::jsonb; end if;
    return game_private.relay_room_adapter(p_event, p_lobby, p_actor, p_playable);
  when 'cs-web' then
    if p_event = 'supported' then return 'true'::jsonb; end if;
    return game_private.cs_web_room_adapter(p_event, p_lobby, p_actor, p_playable);
  when 'poker' then
    if p_event = 'supported' then return 'true'::jsonb; end if;
    return game_private.poker_room_adapter(p_event, p_lobby, p_actor, p_round, p_legacy, p_playable, p_snapshot);
  when 'prop-hunt', 'sniper-duels' then
    if p_event = 'supported' then return 'true'::jsonb; end if;
    return game_private.embedded_game_room_adapter(p_event, p_lobby, p_actor, p_playable);
  else
    return null;
  end case;
end;
$$;

create function game_private.embedded_game_signal(p_lobby uuid, p_peer uuid, p_message jsonb)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  actor uuid := game_private.valid_actor();
  host uuid;
  kind text;
  uuid_pattern constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
begin
  if actor is null then raise exception 'Your session ended. Sign in again.' using errcode = 'PT401'; end if;
  perform game_private.consume_budget(actor);
  select l.host_id into host
    from game_private.lobbies l join public.game_catalog g on g.id = l.game_id
    where l.id = p_lobby and l.game_id in ('prop-hunt', 'sniper-duels') and l.status = 'playing' and g.playable
    for share of l;
  if not found or not exists (
    select 1 from game_private.connections c where c.lobby_id = p_lobby and c.user_id = actor and c.expires_at > now()
  ) then
    raise exception 'An active room seat is required.' using errcode = '42501';
  end if;

  if p_message is not null then
    if p_peer is null or p_peer = actor or (actor <> host and p_peer <> host) or not exists (
      select 1 from game_private.connections c where c.lobby_id = p_lobby and c.user_id = p_peer and c.expires_at > now()
    ) then
      raise exception 'This player is not an active connection peer.' using errcode = '42501';
    end if;
    kind := coalesce(p_message->>'kind', '');
    if jsonb_typeof(p_message) <> 'object' or octet_length(p_message::text) > 24000
      or coalesce(p_message->>'from', '') !~ uuid_pattern
      or (actor = host and kind not in ('offer', 'relay'))
      or (actor <> host and kind not in ('ready', 'answer', 'relay-ready'))
      or (kind <> 'ready' and coalesce(p_message->>'to', '') !~ uuid_pattern)
      or (kind in ('offer', 'answer') and (jsonb_typeof(p_message->'sdp') is distinct from 'string' or p_message->>'sdp' = ''))
      or (p_message ? 'candidates' and jsonb_typeof(p_message->'candidates') <> 'array') then
      raise exception 'Invalid connection setup message.' using errcode = '22023';
    end if;
    insert into game_private.embedded_game_signals (lobby_id, sender, recipient, message)
      values (p_lobby, actor, p_peer, p_message)
      on conflict (lobby_id, sender, recipient) do update set message = excluded.message;
  end if;

  return coalesce((
    select jsonb_agg(jsonb_build_object('sender', s.sender, 'message', s.message) order by s.sender)
    from game_private.embedded_game_signals s
    where s.lobby_id = p_lobby and s.recipient = actor and (actor = host or s.sender = host)
      and exists (select 1 from game_private.connections c where c.lobby_id = p_lobby
        and c.user_id = s.sender and c.expires_at > now())
  ), '[]'::jsonb);
end;
$$;

create function public.embedded_game_signal(
  p_lobby uuid, p_peer uuid default null, p_message jsonb default null
) returns jsonb
language sql
set search_path = ''
as $$
  select game_private.embedded_game_signal(p_lobby, p_peer, p_message);
$$;

revoke all on function game_private.embedded_game_signal(uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.embedded_game_signal(uuid, uuid, jsonb) from public, anon, authenticated;
grant execute on function game_private.embedded_game_signal(uuid, uuid, jsonb) to authenticated;
grant execute on function public.embedded_game_signal(uuid, uuid, jsonb) to authenticated;

create function game_private.embedded_game_relay_allowed(topic text, publishing boolean)
returns boolean
language sql stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
    from game_private.connections c
    join game_private.lobbies l on l.id = c.lobby_id
    join public.game_catalog g on g.id = l.game_id
    cross join lateral (select l.game_id || ':' || l.id || ':' || l.round || ':' as prefix) lane
    where c.user_id = (select game_private.valid_actor()) and c.expires_at > now()
      and l.game_id in ('prop-hunt', 'sniper-duels') and l.status = 'playing' and g.playable
      and (
        (topic = lane.prefix || 'host' and (not publishing or c.user_id = l.host_id))
        or (c.user_id <> l.host_id and topic = lane.prefix || 'peer:' || c.user_id)
        or (not publishing and c.user_id = l.host_id and exists (
          select 1 from game_private.connections peer
          where peer.lobby_id = l.id and peer.user_id <> l.host_id and peer.expires_at > now()
            and topic = lane.prefix || 'peer:' || peer.user_id
        ))
      )
  );
$$;

revoke all on function game_private.embedded_game_relay_allowed(text, boolean) from public, anon, authenticated;
grant execute on function game_private.embedded_game_relay_allowed(text, boolean) to authenticated;

create policy "Read embedded game relay lanes" on realtime.messages
for select to authenticated using (
  extension = 'broadcast' and (select game_private.embedded_game_relay_allowed(realtime.topic(), false))
);

create policy "Publish own embedded game relay lane" on realtime.messages
for insert to authenticated with check (
  extension = 'broadcast' and (select game_private.embedded_game_relay_allowed(realtime.topic(), true))
);

notify pgrst, 'reload schema';
commit;
