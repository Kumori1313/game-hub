BEGIN;

-- Fleet Command: hidden 10x10 fleets placed together, then one shot a turn.
-- Views carry only your own fleet, your shots and where you were fired on.
SET local check_function_bodies = off;

INSERT INTO game_private.board_games(id,name,min_players,max_players,turn_seconds,sort)
VALUES ('fleet','Fleet Command',2,2,45,4);

-- Carrier, Battleship, Cruiser, Submarine, Destroyer.
CREATE FUNCTION game_private.board_fleet_lengths() RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select '{"carrier":5,"battleship":4,"cruiser":3,"submarine":3,"destroyer":2}'::jsonb;
$$;

-- Occupied cells for a placement, or null if it is not a legal fleet.
CREATE FUNCTION game_private.board_fleet_build(p_ships jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  v_id text; v_ship jsonb; v_length integer; v_row integer; v_col integer; v_dir text;
  v_cells integer[]; v_used integer[] := '{}'; v_fleet jsonb := '[]'::jsonb;
begin
  if p_ships is null or jsonb_typeof(p_ships)<>'array' or jsonb_array_length(p_ships)<>5 then return null; end if;
  foreach v_id in array array['carrier','battleship','cruiser','submarine','destroyer'] loop
    if (select count(*) from jsonb_array_elements(p_ships) x where x->>'id'=v_id)<>1 then return null; end if;
    select x into v_ship from jsonb_array_elements(p_ships) x where x->>'id'=v_id;
    v_length := (game_private.board_fleet_lengths()->>v_id)::integer;
    v_dir := v_ship->>'dir';
    if coalesce(v_ship->>'row','') !~ '^[0-9]$' or coalesce(v_ship->>'col','') !~ '^[0-9]$' or v_dir is null or v_dir not in ('h','v') then
      return null;
    end if;
    v_row := (v_ship->>'row')::integer; v_col := (v_ship->>'col')::integer;
    if (v_dir='h' and v_col+v_length>10) or (v_dir='v' and v_row+v_length>10) then return null; end if;
    select array_agg(case when v_dir='h' then v_row*10+v_col+k else (v_row+k)*10+v_col end order by k)
      into v_cells from generate_series(0,v_length-1) k;
    if v_cells && v_used then return null; end if;
    v_used := v_used || v_cells;
    v_fleet := v_fleet || jsonb_build_object('id',v_id,'cells',v_cells);
  end loop;
  return v_fleet;
end;
$$;

CREATE FUNCTION game_private.board_fleet_random() RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_id text; v_length integer; v_row integer; v_col integer; v_dir text;
  v_cells integer[]; v_used integer[] := '{}'; v_ships jsonb := '[]'::jsonb;
begin
  foreach v_id in array array['carrier','battleship','cruiser','submarine','destroyer'] loop
    v_length := (game_private.board_fleet_lengths()->>v_id)::integer;
    loop
      v_dir := case when game_private.board_rand(2)=1 then 'h' else 'v' end;
      v_row := game_private.board_rand(case when v_dir='v' then 11-v_length else 10 end);
      v_col := game_private.board_rand(case when v_dir='h' then 11-v_length else 10 end);
      select array_agg(case when v_dir='h' then v_row*10+v_col+k else (v_row+k)*10+v_col end)
        into v_cells from generate_series(0,v_length-1) k;
      exit when not v_cells && v_used;
    end loop;
    v_used := v_used || v_cells;
    v_ships := v_ships || jsonb_build_object('id',v_id,'row',v_row,'col',v_col,'dir',v_dir);
  end loop;
  return v_ships;
end;
$$;

CREATE FUNCTION game_private.board_fleet_init(p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select game_private.board_base(2) ||
    '{"phase":"placing","first":0,"fleets":[null,null],"shots":[[],[]]}'::jsonb;
$$;

CREATE FUNCTION game_private.board_fleet_actors(s jsonb) RETURNS integer[]
LANGUAGE sql SET search_path TO '' AS $$
  select case
    when (s->>'over')::boolean then '{}'::integer[]
    when s->>'phase'='placing' then coalesce((select array_agg(p) from generate_series(0,1) p where jsonb_typeof(s->'fleets'->p)='null'),'{}')
    else array[(s->>'turn')::integer] end;
$$;

CREATE FUNCTION game_private.board_fleet_moves(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select case
    when (s->>'over')::boolean then '[]'::jsonb
    when s->>'phase'='placing' then case when jsonb_typeof(s->'fleets'->p)='null' then '[{"type":"place_fleet"}]'::jsonb else '[]'::jsonb end
    when p<>(s->>'turn')::integer then '[]'::jsonb
    else coalesce((select jsonb_agg(jsonb_build_object('type','fire','cell',c) order by c) from generate_series(0,99) c
      where not exists(select 1 from jsonb_array_elements(s->'shots'->p) x where (x->>'cell')::integer=c)),'[]'::jsonb) end;
$$;

CREATE FUNCTION game_private.board_fleet_apply(s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_state jsonb := s;
  v_fleet jsonb;
  v_cell integer;
  v_hit jsonb;
  v_fired integer[];
  v_sunk boolean := false;
  v_shot jsonb;
begin
  if m->>'type'='place_fleet' then
    v_fleet := game_private.board_fleet_build(
      case when m ? 'ships' then m->'ships' else game_private.board_fleet_random() end);
    if v_fleet is null then raise exception 'Invalid fleet placement.' using errcode='22023'; end if;
    v_state := jsonb_set(v_state,array['fleets',p::text],v_fleet);
    if jsonb_typeof(v_state->'fleets'->0)<>'null' and jsonb_typeof(v_state->'fleets'->1)<>'null' then
      v_state := v_state || jsonb_build_object('phase','firing','turn',(v_state->>'first')::integer);
    end if;
    return jsonb_build_object('state',v_state,'events',jsonb_build_array(jsonb_build_object('type','placed','by',p)));
  end if;
  v_cell := (m->>'cell')::integer;
  select x into v_hit from jsonb_array_elements(s->'fleets'->(1-p)) x where x->'cells' @> to_jsonb(v_cell);
  select coalesce(array_agg((x->>'cell')::integer),'{}') || v_cell into v_fired from jsonb_array_elements(s->'shots'->p) x;
  if v_hit is not null then
    select bool_and(c::integer = any(v_fired)) into v_sunk from jsonb_array_elements_text(v_hit->'cells') c;
  end if;
  v_shot := jsonb_build_object('cell',v_cell,
    'result',case when v_sunk then 'sunk' when v_hit is not null then 'hit' else 'miss' end,
    'ship',case when v_sunk then v_hit->>'id' end);
  v_state := jsonb_set(v_state,array['shots',p::text],(s->'shots'->p) || v_shot);
  if (select bool_and(c::integer = any(v_fired)) from jsonb_array_elements(s->'fleets'->(1-p)) x,
      jsonb_array_elements_text(x->'cells') c) then
    v_state := game_private.board_finish(v_state,p,'fleet_sunk');
  else
    v_state := v_state || jsonb_build_object('turn',1-p);
  end if;
  return jsonb_build_object('state',v_state,'events',
    jsonb_build_array(jsonb_build_object('type','shot','by',p) || v_shot));
end;
$$;

-- Hunt and target using only this player's own shot results.
CREATE FUNCTION game_private.board_fleet_target(s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  dr constant integer[] := array[0,0,1,-1];
  dc constant integer[] := array[1,-1,0,0];
  v_fired integer[] := '{}';
  v_hits integer[] := '{}';
  v_lines integer[] := '{}';
  v_near integer[] := '{}';
  v_line integer[];
  v_shot jsonb;
  v_cell integer; v_hit integer; r integer; c integer; y integer; x integer; v_length integer;
  v_pool integer[];
begin
  for v_shot in select value from jsonb_array_elements(s->'shots'->p) loop
    v_cell := (v_shot->>'cell')::integer;
    v_fired := v_fired || v_cell;
    continue when v_shot->>'result'='miss';
    v_hits := v_hits || v_cell;
    continue when v_shot->>'result'<>'sunk';
    v_length := (game_private.board_fleet_lengths()->>(v_shot->>'ship'))::integer;
    for d in 1..4 loop
      v_line := '{}';
      for k in 0..v_length-1 loop
        y := v_cell/10+dr[d]*k; x := v_cell%10+dc[d]*k;
        exit when y<0 or y>9 or x<0 or x>9 or not (y*10+x) = any(v_hits);
        v_line := v_line || (y*10+x);
      end loop;
      if cardinality(v_line)=v_length then
        select coalesce(array_agg(h),'{}') into v_hits from unnest(v_hits) h where not h = any(v_line);
        exit;
      end if;
    end loop;
  end loop;
  foreach v_hit in array v_hits loop
    r := v_hit/10; c := v_hit%10;
    for d in 1..4 loop
      y := r+dr[d]; x := c+dc[d];
      continue when y<0 or y>9 or x<0 or x>9 or (y*10+x) = any(v_fired);
      v_near := v_near || (y*10+x);
      if r-dr[d] between 0 and 9 and c-dc[d] between 0 and 9 and ((r-dr[d])*10+c-dc[d]) = any(v_hits) then
        v_lines := v_lines || (y*10+x);
      end if;
    end loop;
  end loop;
  v_pool := case when cardinality(v_lines)>0 then v_lines else v_near end;
  if cardinality(v_pool)=0 then
    select coalesce(array_agg(n),'{}') into v_pool from generate_series(0,99) n
      where not n = any(v_fired) and (n/10+n%10)%2=0;
  end if;
  if cardinality(v_pool)=0 then
    select array_agg(n) into v_pool from generate_series(0,99) n where not n = any(v_fired);
  end if;
  return jsonb_build_object('type','fire','cell',v_pool[game_private.board_rand(cardinality(v_pool))+1]);
end;
$$;

CREATE FUNCTION game_private.board_fleet_bot(s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select case
    when s->>'phase'='placing' then jsonb_build_object('type','place_fleet','ships',game_private.board_fleet_random())
    when p_level='easy' then game_private.board_pick(game_private.board_fleet_moves(s,p))
    else game_private.board_fleet_target(s,p) end;
$$;

CREATE FUNCTION game_private.board_fleet_view(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select (s - 'fleets' - 'shots' - 'first') || jsonb_build_object(
    'ships', s->'fleets'->p,
    'placed', jsonb_build_array(jsonb_typeof(s->'fleets'->0)<>'null', jsonb_typeof(s->'fleets'->1)<>'null'),
    'shots', s->'shots'->p,
    'incoming', s->'shots'->(1-p));
$$;

CREATE FUNCTION game_private.board_fleet_remove(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_forfeit_two(s,p); $$;

DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='game_private' and p.proname like 'board\_fleet\_%'
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end;
$$;

COMMIT;
