begin;

alter table public.game_catalog drop constraint game_catalog_capacity_check,
  add constraint game_catalog_capacity_check check (capacity between 2 and case when id='sling-fight' then 7 else 6 end);
alter table game_private.lobbies drop constraint lobbies_capacity_check,
  add constraint lobbies_capacity_check check (capacity between 2 and case when game_id='sling-fight' then 7 else 6 end);
alter table public.lobby_summaries drop constraint lobby_summaries_capacity_check,
  add constraint lobby_summaries_capacity_check check (capacity between 2 and case when game_id='sling-fight' then 7 else 6 end);
alter table game_private.memberships drop constraint seat_range,
  add constraint seat_range check (seat between 1 and 7);

create function game_private.sling_check_seat() returns trigger
language plpgsql set search_path = '' as $$
begin
  if new.seat=7 and not exists (
    select 1 from game_private.lobbies where id=new.lobby_id and game_id='sling-fight' and capacity=7
  ) then raise exception 'Seat seven is reserved for Sling Fight.' using errcode='23514'; end if;
  return new;
end;
$$;
revoke all on function game_private.sling_check_seat() from public, anon, authenticated;
create trigger sling_check_seat before insert or update of seat, lobby_id on game_private.memberships
for each row execute function game_private.sling_check_seat();

insert into public.game_catalog (id,name,min_players,capacity,playable,contract_version,launch_path)
values ('sling-fight','Sling Fight',2,7,false,2,'/sling-fight/');

create table game_private.sling_rounds (
  lobby_id uuid primary key references game_private.lobbies(id) on delete cascade,
  host_connection uuid,
  relay_epoch uuid not null default gen_random_uuid(),
  relay_until timestamptz not null default '-infinity',
  result jsonb
);
create table game_private.sling_signals (
  lobby_id uuid not null references game_private.sling_rounds(lobby_id) on delete cascade,
  sender uuid not null,
  recipient uuid not null,
  packet jsonb not null,
  primary key (lobby_id, sender, recipient),
  foreign key (lobby_id, sender) references game_private.memberships(lobby_id, user_id) on delete cascade,
  foreign key (lobby_id, recipient) references game_private.memberships(lobby_id, user_id) on delete cascade
);
alter table game_private.sling_rounds enable row level security;
alter table game_private.sling_signals enable row level security;
revoke all on game_private.sling_rounds, game_private.sling_signals from public, anon, authenticated;

create function game_private.sling_room(p_event text, p_lobby uuid, p_actor uuid, p_playable boolean)
returns jsonb language plpgsql set search_path = '' as $$
declare
  room game_private.lobbies;
  removed integer;
begin
  if p_event='snapshot' then
    return jsonb_build_object('sling_result', (select result from game_private.sling_rounds where lobby_id=p_lobby));
  end if;
  if p_event not in ('start','leave','prune','rematch','cancel_rematch') then return null; end if;
  select * into strict room from game_private.lobbies where id=p_lobby;
  if p_event='start' then
    if room.status='playing' then return to_jsonb(p_lobby); end if;
    if not p_playable or room.status<>'waiting' then raise exception 'Online Sling Fight is unavailable.'; end if;
    if (select count(*) from game_private.memberships where lobby_id=p_lobby) < 2 then
      raise exception 'At least two connected guests are required.';
    end if;
    insert into game_private.sling_rounds(lobby_id) values(p_lobby);
    update game_private.lobbies set status='playing', round=round+1 where id=p_lobby;
    perform game_private.sync_summary(p_lobby);
    return to_jsonb(p_lobby);
  end if;
  if p_event in ('rematch','cancel_rematch') then raise exception 'Create a new lobby for another match.'; end if;
  if p_event='leave' then
    delete from game_private.memberships where lobby_id=p_lobby and user_id=p_actor;
  else
    delete from game_private.connections where lobby_id=p_lobby and expires_at<=now();
    delete from game_private.memberships m where m.lobby_id=p_lobby and not exists (
      select 1 from game_private.connections c where c.lobby_id=m.lobby_id and c.user_id=m.user_id
    );
  end if;
  get diagnostics removed = row_count;
  if room.status in ('waiting','playing') and not exists (
    select 1 from game_private.memberships where lobby_id=p_lobby and user_id=room.host_id
  ) then
    perform game_private.close_lobby(p_lobby,'The host left. The match was interrupted.');
    update game_private.sling_rounds set relay_until='-infinity' where lobby_id=p_lobby;
    delete from game_private.sling_signals where lobby_id=p_lobby;
  elsif removed>0 then
    update game_private.sling_rounds set relay_epoch=gen_random_uuid() where lobby_id=p_lobby;
  end if;
  if removed>0 then perform game_private.sync_summary(p_lobby); end if;
  return 'true'::jsonb;
end;
$$;
revoke all on function game_private.sling_room(text,uuid,uuid,boolean) from public, anon, authenticated;

alter function game_private.dispatch_room_game(text,text,uuid,uuid,integer,boolean,boolean,jsonb)
  rename to dispatch_room_game_before_sling_fight;
create function game_private.dispatch_room_game(
  p_game text, p_event text, p_lobby uuid default null, p_actor uuid default null,
  p_round integer default null, p_legacy boolean default false, p_playable boolean default false,
  p_snapshot jsonb default null
) returns jsonb language plpgsql set search_path = '' as $$
begin
  if p_game='sling-fight' then
    if p_event='supported' then return 'true'::jsonb; end if;
    return game_private.sling_room(p_event,p_lobby,p_actor,p_playable);
  end if;
  return game_private.dispatch_room_game_before_sling_fight(p_game,p_event,p_lobby,p_actor,p_round,p_legacy,p_playable,p_snapshot);
end;
$$;
revoke all on function game_private.dispatch_room_game(text,text,uuid,uuid,integer,boolean,boolean,jsonb)
  from public, anon, authenticated;

create function game_private.sling_exchange(
  p_lobby uuid, p_round integer, p_connection uuid, p_messages jsonb, p_relay boolean, p_finish jsonb
) returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  actor uuid := game_private.valid_actor();
  room game_private.lobbies;
  match game_private.sling_rounds;
  message jsonb;
  destination uuid;
  host boolean;
  uuid_pattern constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
begin
  if actor is null then raise exception 'Your session ended. Sign in again.' using errcode='PT401'; end if;
  perform game_private.consume_budget(actor);
  select l.* into room from game_private.lobbies l join public.game_catalog g on g.id=l.game_id
  where l.id=p_lobby and l.game_id='sling-fight' and g.playable and l.round=p_round
    and l.status in ('playing','finished') for update of l;
  if not found or not exists (
    select 1 from game_private.connections where lobby_id=p_lobby and user_id=actor
      and connection_id=p_connection and expires_at>now()
  ) then raise exception 'An active Sling Fight seat is required.' using errcode='42501'; end if;
  host := room.host_id=actor;
  select * into strict match from game_private.sling_rounds where lobby_id=p_lobby;
  if room.status='finished' then
    return jsonb_build_object('finished',true,'result',match.result,'signals','[]'::jsonb,'relay',null);
  end if;
  if host and match.host_connection is null then
    update game_private.sling_rounds set host_connection=p_connection where lobby_id=p_lobby;
  elsif host and match.host_connection is distinct from p_connection then
    raise exception 'The original host tab is already running this match.' using errcode='42501';
  end if;

  if p_finish is not null then
    if not host or jsonb_typeof(p_finish) <> 'object' or octet_length(p_finish::text)>2048
      or jsonb_typeof(p_finish->'scores') is distinct from 'array'
      or jsonb_typeof(p_finish->'winners') is distinct from 'array' then
      raise exception 'Invalid match result.' using errcode='42501';
    end if;
    if jsonb_array_length(p_finish->'scores')>7 or jsonb_array_length(p_finish->'winners')>7
      or exists (select 1 from jsonb_array_elements(p_finish->'scores') as scores(entry)
        where jsonb_typeof(entry) is distinct from 'object'
          or coalesce(entry->>'seat','') !~ '^[1-7]$'
          or jsonb_typeof(entry->'name') is distinct from 'string'
          or char_length(entry->>'name')>48
          or coalesce(entry->>'kills','') !~ '^[0-9]{1,2}$'
          or coalesce(entry->>'deaths','') !~ '^[0-9]{1,3}$')
      or exists (select 1 from jsonb_array_elements(p_finish->'winners') as winners(entry)
        where jsonb_typeof(entry) is distinct from 'number' or entry::text !~ '^[1-7]$') then
      raise exception 'Invalid match result.' using errcode='22023';
    end if;
    update game_private.sling_rounds set result=p_finish, relay_until='-infinity' where lobby_id=p_lobby;
    update game_private.lobbies set status='finished',closed_at=now() where id=p_lobby;
    perform game_private.sync_summary(p_lobby);
    delete from game_private.sling_signals where lobby_id=p_lobby;
    return jsonb_build_object('finished',true,'result',p_finish,'signals','[]'::jsonb,'relay',null);
  end if;

  if jsonb_typeof(p_messages) is distinct from 'array' or octet_length(p_messages::text)>98000 then
    raise exception 'Invalid connection setup.' using errcode='22023';
  end if;
  if jsonb_array_length(p_messages)>6 then raise exception 'Too many peer messages.' using errcode='22023'; end if;
  for message in select value from jsonb_array_elements(p_messages) loop
    if coalesce(message->>'peer','') !~ uuid_pattern or coalesce(message->>'id','') !~ uuid_pattern
      or coalesce(message->>'client','') !~ uuid_pattern
      or jsonb_typeof(message->'fallback') is distinct from 'boolean'
      or octet_length(message::text)>16000
      or (message ? 'description' and (
        jsonb_typeof(message->'description'->'sdp') is distinct from 'string'
        or coalesce(message->'description'->>'type','') <> case when host then 'offer' else 'answer' end
      )) then raise exception 'Invalid peer signal.' using errcode='22023'; end if;
    destination := (message->>'peer')::uuid;
    if destination=actor or (not host and destination<>room.host_id) then
      raise exception 'Invalid connection peer.' using errcode='42501';
    end if;
    if exists (select 1 from game_private.connections
      where lobby_id=p_lobby and user_id=destination and expires_at>now()) then
      insert into game_private.sling_signals values (p_lobby,actor,destination,message-'peer')
      on conflict (lobby_id,sender,recipient) do update set packet=excluded.packet;
    end if;
  end loop;

  if host and p_relay then
    perform pg_advisory_xact_lock(hashtextextended('sling-fight-relay',0));
    if not exists (select 1 from game_private.sling_rounds where lobby_id<>p_lobby and relay_until>now()) then
      update game_private.sling_rounds set relay_until=now()+interval '12 seconds' where lobby_id=p_lobby;
    end if;
  end if;
  return jsonb_build_object(
    'finished',false,'result',null,
    'relay',(select relay_epoch from game_private.sling_rounds where lobby_id=p_lobby and relay_until>now()),
    'signals',coalesce((select jsonb_agg(jsonb_build_object('sender',s.sender,'packet',s.packet))
      from game_private.sling_signals s
      where s.lobby_id=p_lobby and s.recipient=actor and exists (
        select 1 from game_private.connections c where c.lobby_id=p_lobby and c.user_id=s.sender and c.expires_at>now()
      )), '[]'::jsonb)
  );
end;
$$;

create function public.sling_exchange(
  p_lobby uuid, p_round integer, p_connection uuid, p_messages jsonb default '[]',
  p_relay boolean default false, p_finish jsonb default null
) returns jsonb language sql set search_path = '' as $$
  select game_private.sling_exchange(p_lobby,p_round,p_connection,p_messages,p_relay,p_finish);
$$;
revoke all on function game_private.sling_exchange(uuid,integer,uuid,jsonb,boolean,jsonb),
  public.sling_exchange(uuid,integer,uuid,jsonb,boolean,jsonb) from public, anon, authenticated;
grant execute on function game_private.sling_exchange(uuid,integer,uuid,jsonb,boolean,jsonb),
  public.sling_exchange(uuid,integer,uuid,jsonb,boolean,jsonb) to authenticated;

create function game_private.sling_lane(topic text, publishing boolean)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from game_private.connections c
    join game_private.lobbies l on l.id=c.lobby_id
    join public.game_catalog g on g.id=l.game_id
    join game_private.sling_rounds r on r.lobby_id=l.id
    cross join lateral (select 'sling-fight:'||l.id||':'||l.round||':'||r.relay_epoch||':' as prefix) lane
    where c.user_id=(select game_private.valid_actor()) and c.expires_at>now()
      and l.game_id='sling-fight' and l.status='playing' and g.playable and r.relay_until>now()
      and (
        (topic=lane.prefix||'host' and (not publishing or (c.user_id=l.host_id and c.connection_id=r.host_connection)))
        or (topic=lane.prefix||'guest:'||c.user_id and c.user_id<>l.host_id)
        or (not publishing and c.user_id=l.host_id and c.connection_id=r.host_connection and exists (
          select 1 from game_private.connections peer
          where peer.lobby_id=l.id and peer.user_id<>l.host_id and peer.expires_at>now()
            and topic=lane.prefix||'guest:'||peer.user_id
        ))
      )
  );
$$;
revoke all on function game_private.sling_lane(text,boolean) from public, anon, authenticated;
grant execute on function game_private.sling_lane(text,boolean) to authenticated;
create policy "Read Sling Fight match broadcasts" on realtime.messages for select to authenticated
using (extension='broadcast' and (select game_private.sling_lane(realtime.topic(),false)));
create policy "Send Sling Fight match broadcasts" on realtime.messages for insert to authenticated
with check (extension='broadcast' and (select game_private.sling_lane(realtime.topic(),true)));

notify pgrst,'reload schema';
commit;
