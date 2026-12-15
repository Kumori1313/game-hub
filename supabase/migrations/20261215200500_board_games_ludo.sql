BEGIN;

-- Ludo. A token's progress is -1 in base, 0..50 on the 52-square loop counted
-- from its color's start, 51..55 in the home column and 56 home. Dice are
-- rolled here; a browser never chooses a die.
SET local check_function_bodies = off;

INSERT INTO game_private.board_games(id,name,min_players,max_players,turn_seconds,sort)
VALUES ('ludo','Ludo',2,4,30,6);

CREATE FUNCTION game_private.board_ludo_square(p_color integer, p_progress integer) RETURNS integer
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$ select (p_color*13+p_progress)%52; $$;

CREATE FUNCTION game_private.board_ludo_safe(p_square integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$ select p_square in (0,8,13,21,26,34,39,47); $$;

-- Other players' tokens on one loop square.
CREATE FUNCTION game_private.board_ludo_others(s jsonb, p integer, p_square integer)
RETURNS TABLE(player integer, token integer)
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select q, t from generate_series(0,(s->>'n')::integer-1) q, generate_series(0,3) t
  where q<>p and not (s->'out'->>q)::boolean
    and (s->'tokens'->q->>t)::integer between 0 and 50
    and game_private.board_ludo_square((s->'colors'->>q)::integer,(s->'tokens'->q->>t)::integer)=p_square;
$$;

-- Where a token would land, or null if it cannot move.
CREATE FUNCTION game_private.board_ludo_to(s jsonb, p integer, p_token integer, p_die integer) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare v_progress integer := (s->'tokens'->p->>p_token)::integer; v_to integer;
begin
  if v_progress=56 or (v_progress<0 and p_die<>6) then return null; end if;
  v_to := case when v_progress<0 then 0 else v_progress+p_die end;
  if v_to>56 then return null; end if;
  -- Two tokens of one color form a block that cannot be landed on.
  if v_to<=50 and exists(select 1 from game_private.board_ludo_others(s,p,
      game_private.board_ludo_square((s->'colors'->>p)::integer,v_to)) o group by o.player having count(*)>=2) then
    return null;
  end if;
  return v_to;
end;
$$;

CREATE FUNCTION game_private.board_ludo_init(p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select game_private.board_base(p_n) || jsonb_build_object(
    'colors', case p_n when 2 then '[0,2]'::jsonb when 3 then '[0,1,2]'::jsonb else '[0,1,2,3]'::jsonb end,
    'tokens', (select jsonb_agg('[-1,-1,-1,-1]'::jsonb) from generate_series(1,p_n)),
    'die', null, 'sixes', 0);
$$;

CREATE FUNCTION game_private.board_ludo_actors(s jsonb) RETURNS integer[]
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_turn_actors(s); $$;

CREATE FUNCTION game_private.board_ludo_moves(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select case
    when (s->>'over')::boolean or p<>(s->>'turn')::integer then '[]'::jsonb
    when s->>'die' is null then '[{"type":"roll"}]'::jsonb
    else coalesce((select jsonb_agg(jsonb_build_object('type','move_token','token',t) order by t) from generate_series(0,3) t
      where game_private.board_ludo_to(s,p,t,(s->>'die')::integer) is not null),'[]'::jsonb) end;
$$;

CREATE FUNCTION game_private.board_ludo_pass(s jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select s || jsonb_build_object('die',null,'sixes',0,'turn',game_private.board_next(s,(s->>'turn')::integer,1,1));
$$;

CREATE FUNCTION game_private.board_ludo_apply(s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_state jsonb := s;
  v_die integer;
  v_events jsonb;
  v_token integer;
  v_from integer;
  v_to integer;
  v_square integer;
  v_captured jsonb := '[]'::jsonb;
  v_victim record;
  v_sixes integer;
begin
  if m->>'type'='roll' then
    -- Only tests pass a die; board_action builds roll moves without one.
    v_die := coalesce((m->>'die')::integer,game_private.board_rand(6)+1);
    v_events := jsonb_build_array(jsonb_build_object('type','roll','by',p,'die',v_die));
    v_sixes := case when v_die=6 then (s->>'sixes')::integer+1 else 0 end;
    v_state := v_state || jsonb_build_object('die',v_die,'sixes',v_sixes);
    if v_sixes>=3 then
      v_events := v_events || jsonb_build_object('type','three_sixes','by',p);
      v_state := game_private.board_ludo_pass(v_state);
    elsif jsonb_array_length(game_private.board_ludo_moves(v_state,p))=0 then
      v_events := v_events || jsonb_build_object('type','no_move','by',p);
      v_state := game_private.board_ludo_pass(v_state);
    end if;
    return jsonb_build_object('state',v_state,'events',v_events);
  end if;
  v_token := (m->>'token')::integer;
  v_die := (s->>'die')::integer;
  v_from := (s->'tokens'->p->>v_token)::integer;
  v_to := game_private.board_ludo_to(s,p,v_token,v_die);
  if v_to<=50 then
    v_square := game_private.board_ludo_square((s->'colors'->>p)::integer,v_to);
    if not game_private.board_ludo_safe(v_square) then
      for v_victim in select * from game_private.board_ludo_others(s,p,v_square) order by player, token loop
        v_captured := v_captured || jsonb_build_array(jsonb_build_array(v_victim.player,v_victim.token));
        v_state := jsonb_set(v_state,array['tokens',v_victim.player::text,v_victim.token::text],'-1'::jsonb);
      end loop;
    end if;
  end if;
  v_state := jsonb_set(v_state,array['tokens',p::text,v_token::text],to_jsonb(v_to));
  v_events := jsonb_build_array(jsonb_build_object('type','token','by',p,'token',v_token,'from',v_from,'to',v_to,'captured',v_captured));
  if (select bool_and(x::integer=56) from jsonb_array_elements_text(v_state->'tokens'->p) x) then
    v_state := game_private.board_finish(v_state || '{"die":null}'::jsonb,p,'all_home');
  elsif v_die=6 then
    v_state := v_state || '{"die":null}'::jsonb;
  else
    v_state := game_private.board_ludo_pass(v_state);
  end if;
  return jsonb_build_object('state',v_state,'events',v_events);
end;
$$;

CREATE FUNCTION game_private.board_ludo_threatened(s jsonb, p integer, p_square integer) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select not game_private.board_ludo_safe(p_square) and exists(
    select 1 from generate_series(0,(s->>'n')::integer-1) q, generate_series(0,3) t,
      lateral (select (s->'tokens'->q->>t)::integer as progress) x,
      lateral (select (p_square - game_private.board_ludo_square((s->'colors'->>q)::integer,x.progress) + 52) % 52 as gap) y
    where q<>p and not (s->'out'->>q)::boolean and x.progress between 0 and 50
      and y.gap between 1 and 6 and x.progress+y.gap<=50);
$$;

-- Easy moves at random. Hard prefers finishing, captures, leaving base and
-- safety.
CREATE FUNCTION game_private.board_ludo_bot(s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_moves jsonb := game_private.board_ludo_moves(s,p);
  v_move jsonb; v_best jsonb; v_from integer; v_to integer; v_at integer;
  v_color integer := (s->'colors'->>p)::integer;
  v_score integer; v_top integer := -2147483647;
begin
  if p_level='easy' or jsonb_array_length(v_moves)=1 then return game_private.board_pick(v_moves); end if;
  for v_move in select value from jsonb_array_elements(v_moves) loop
    v_from := (s->'tokens'->p->>(v_move->>'token')::integer)::integer;
    v_to := game_private.board_ludo_to(s,p,(v_move->>'token')::integer,(s->>'die')::integer);
    v_score := v_to;
    if v_to=56 then v_score := v_score+1000; end if;
    if v_from<0 then v_score := v_score+300; end if;
    if v_from<=50 and v_to>50 and v_to<56 then v_score := v_score+200; end if;
    if v_to<=50 then
      v_at := game_private.board_ludo_square(v_color,v_to);
      if not game_private.board_ludo_safe(v_at) and exists(select 1 from game_private.board_ludo_others(s,p,v_at)) then v_score := v_score+500; end if;
      if game_private.board_ludo_safe(v_at) then v_score := v_score+150;
      elsif game_private.board_ludo_threatened(s,p,v_at) then v_score := v_score-200;
      end if;
    end if;
    if v_from between 0 and 50 and game_private.board_ludo_threatened(s,p,game_private.board_ludo_square(v_color,v_from)) then
      v_score := v_score+100;
    end if;
    if v_score>v_top then v_top := v_score; v_best := v_move; end if;
  end loop;
  return v_best;
end;
$$;

CREATE FUNCTION game_private.board_ludo_view(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select s; $$;

CREATE FUNCTION game_private.board_ludo_remove(s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare v_state jsonb := jsonb_set(s,array['out',p::text],'true'::jsonb); v_winner integer;
begin
  v_state := jsonb_set(v_state,array['tokens',p::text],'[-1,-1,-1,-1]'::jsonb);
  if game_private.board_active(v_state)<2 then
    select i into v_winner from generate_series(0,(s->>'n')::integer-1) i where not (v_state->'out'->>i)::boolean limit 1;
    v_state := game_private.board_finish(v_state,v_winner,'forfeit');
  elsif (s->>'turn')::integer=p then
    v_state := game_private.board_ludo_pass(v_state);
  end if;
  return jsonb_build_object('state',v_state,'events',jsonb_build_array(jsonb_build_object('type','left','by',p)));
end;
$$;

DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='game_private' and p.proname like 'board\_ludo\_%'
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end;
$$;

COMMIT;
