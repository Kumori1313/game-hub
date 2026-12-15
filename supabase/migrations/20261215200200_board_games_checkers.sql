BEGIN;

-- Checkers (American rules). Row 0 is the top. Dark (player 0, 'd'/'D') moves
-- up and goes first; light is 'l'/'L'. A multi-jump is several moves by the
-- same piece within one turn.
SET local check_function_bodies = off;

INSERT INTO game_private.board_games(id,name,min_players,max_players,turn_seconds,sort)
VALUES ('checkers','Checkers',2,2,60,2);

CREATE FUNCTION game_private.board_checkers_owner(p_piece text) RETURNS integer
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select case when p_piece in ('d','D') then 0 when p_piece in ('l','L') then 1 else -1 end;
$$;

-- Jumps (p_distance 2) or plain steps (1) for the piece on one square.
CREATE FUNCTION game_private.board_checkers_from(b text, p_from integer, p_distance integer) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  v_piece text := substr(b,p_from+1,1);
  v_owner integer := game_private.board_checkers_owner(substr(b,p_from+1,1));
  r integer := p_from/8; c integer := p_from%8;
  dr integer; dc integer; tr integer; tc integer;
  v_list jsonb := '[]'::jsonb;
begin
  for i in 0..3 loop
    dr := case when i<2 then -1 else 1 end;
    dc := case when i%2=0 then -1 else 1 end;
    continue when (v_piece='d' and dr=1) or (v_piece='l' and dr=-1);
    tr := r+dr*p_distance; tc := c+dc*p_distance;
    continue when tr<0 or tr>7 or tc<0 or tc>7;
    continue when substr(b,tr*8+tc+1,1)<>'.';
    continue when p_distance=2 and game_private.board_checkers_owner(substr(b,(r+dr)*8+c+dc+1,1))<>1-v_owner;
    v_list := v_list || jsonb_build_object('type','move','from',p_from,'to',tr*8+tc);
  end loop;
  return v_list;
end;
$$;

CREATE FUNCTION game_private.board_checkers_legal(b text, p integer, p_chain integer) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare v_jumps jsonb := '[]'::jsonb; v_steps jsonb := '[]'::jsonb;
begin
  if p_chain is not null then return game_private.board_checkers_from(b,p_chain,2); end if;
  for i in 0..63 loop
    continue when game_private.board_checkers_owner(substr(b,i+1,1))<>p;
    v_jumps := v_jumps || game_private.board_checkers_from(b,i,2);
    if jsonb_array_length(v_jumps)=0 then v_steps := v_steps || game_private.board_checkers_from(b,i,1); end if;
  end loop;
  return case when jsonb_array_length(v_jumps)>0 then v_jumps else v_steps end;
end;
$$;

CREATE FUNCTION game_private.board_checkers_init(p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select game_private.board_base(2) || jsonb_build_object('board',b,'chain',null,'quiet',0,
    'seen',jsonb_build_object(b||'0',1),'last',null)
  from (values ('.l.l.l.ll.l.l.l..l.l.l.l................d.d.d.d..d.d.d.dd.d.d.d.')) v(b);
$$;

CREATE FUNCTION game_private.board_checkers_actors(s jsonb) RETURNS integer[]
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_turn_actors(s); $$;

CREATE FUNCTION game_private.board_checkers_moves(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select case when (s->>'over')::boolean or p<>(s->>'turn')::integer then '[]'::jsonb
    else game_private.board_checkers_legal(s->>'board',p,(s->>'chain')::integer) end;
$$;

CREATE FUNCTION game_private.board_checkers_apply(s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_from integer := (m->>'from')::integer;
  v_to integer := (m->>'to')::integer;
  v_board text := s->>'board';
  v_piece text := substr(s->>'board',(m->>'from')::integer+1,1);
  v_man boolean;
  v_jump boolean;
  v_captured integer;
  v_promoted boolean;
  v_quiet integer := (s->>'quiet')::integer;
  v_seen jsonb := s->'seen';
  v_state jsonb;
  v_events jsonb;
  v_key text;
  v_count integer;
begin
  v_man := v_piece in ('d','l');
  v_jump := abs(v_from/8 - v_to/8)=2;
  if v_jump then
    v_captured := (v_from+v_to)/2;
    v_board := overlay(v_board placing '.' from v_captured+1 for 1);
  end if;
  v_promoted := v_man and v_to/8 = case when p=0 then 0 else 7 end;
  if v_promoted then v_piece := upper(v_piece); end if;
  v_board := overlay(v_board placing '.' from v_from+1 for 1);
  v_board := overlay(v_board placing v_piece from v_to+1 for 1);
  v_events := jsonb_build_array(jsonb_build_object('type','move','by',p,'from',v_from,'to',v_to,
    'captured',v_captured,'king',v_promoted));
  if v_jump or v_man then v_seen := '{}'::jsonb; end if;
  if v_jump or v_promoted then v_quiet := 0; end if;
  v_state := s || jsonb_build_object('board',v_board,'last',jsonb_build_array(v_from,v_to),'seen',v_seen,'quiet',v_quiet);
  if v_jump and not v_promoted and jsonb_array_length(game_private.board_checkers_from(v_board,v_to,2))>0 then
    return jsonb_build_object('state',v_state || jsonb_build_object('chain',v_to),'events',v_events);
  end if;
  if not (v_jump or s->>'chain' is not null or v_promoted) then v_quiet := v_quiet+1; end if;
  v_key := v_board || (1-p)::text;
  v_count := coalesce((v_seen->>v_key)::integer,0)+1;
  v_state := v_state || jsonb_build_object('chain',null,'turn',1-p,'quiet',v_quiet,
    'seen',v_seen || jsonb_build_object(v_key,v_count));
  if jsonb_array_length(game_private.board_checkers_legal(v_board,1-p,null))=0 then
    v_state := game_private.board_finish(v_state,p,'no_moves');
  elsif v_quiet>=80 then
    v_state := game_private.board_finish(v_state,null,'forty_moves');
  elsif v_count>=3 then
    v_state := game_private.board_finish(v_state,null,'repetition');
  end if;
  return jsonb_build_object('state',v_state,'events',v_events);
end;
$$;

CREATE FUNCTION game_private.board_checkers_evaluate(s jsonb, p_me integer) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare b text := s->>'board'; c text; v integer; v_total integer := 0; r integer;
begin
  if (s->>'over')::boolean then
    return case when s->>'winner' is null then 0 when (s->>'winner')::integer=p_me then 100000 else -100000 end;
  end if;
  for i in 0..63 loop
    c := substr(b,i+1,1);
    continue when c='.';
    r := i/8;
    v := case when c in ('D','L') then 175 else 100 end;
    if c='d' then v := v+(7-r)*3+case when r=7 then 8 else 0 end; end if;
    if c='l' then v := v+r*3+case when r=0 then 8 else 0 end; end if;
    if i%8 in (0,7) then v := v+5; end if;
    v_total := v_total + case when game_private.board_checkers_owner(c)=p_me then v else -v end;
  end loop;
  return v_total;
end;
$$;

-- Looks p_turns whole turns ahead; a multi-jump counts as one turn.
CREATE FUNCTION game_private.board_checkers_search(s jsonb, p_me integer, p_turns integer) RETURNS integer
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_player integer := (s->>'turn')::integer;
  v_move jsonb; v_next jsonb; v_value integer; v_best integer;
begin
  if (s->>'over')::boolean or p_turns=0 then return game_private.board_checkers_evaluate(s,p_me); end if;
  for v_move in select value from jsonb_array_elements(
      game_private.board_checkers_legal(s->>'board',v_player,(s->>'chain')::integer)) loop
    v_next := game_private.board_checkers_apply(s,v_player,v_move)->'state';
    v_value := game_private.board_checkers_search(v_next,p_me,
      case when (v_next->>'turn')::integer=v_player and not (v_next->>'over')::boolean then p_turns else p_turns-1 end);
    v_best := case when v_player=p_me then greatest(v_best,v_value) else least(v_best,v_value) end;
  end loop;
  return v_best;
end;
$$;

CREATE FUNCTION game_private.board_checkers_bot(s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_moves jsonb := game_private.board_checkers_moves(s,p);
  v_move jsonb; v_next jsonb; v_value integer; v_top integer := -2147483647;
  v_best jsonb := '[]'::jsonb;
begin
  if p_level='easy' or jsonb_array_length(v_moves)=1 then return game_private.board_pick(v_moves); end if;
  for v_move in select value from jsonb_array_elements(v_moves) loop
    v_next := game_private.board_checkers_apply(s,p,v_move)->'state';
    v_value := game_private.board_checkers_search(v_next,p,
      case when (v_next->>'turn')::integer=p and not (v_next->>'over')::boolean then 2 else 1 end);
    if v_value>v_top then v_top := v_value; v_best := jsonb_build_array(v_move);
    elsif v_value=v_top then v_best := v_best || v_move;
    end if;
  end loop;
  return game_private.board_pick(v_best);
end;
$$;

CREATE FUNCTION game_private.board_checkers_view(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select s - 'seen'; $$;

CREATE FUNCTION game_private.board_checkers_remove(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_forfeit_two(s,p); $$;

DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='game_private' and p.proname like 'board\_checkers\_%'
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end;
$$;

COMMIT;
