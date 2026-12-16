BEGIN;

-- Drop Four: 7 columns by 6 rows. Row 0 (cells 0-6) is the bottom.
SET local check_function_bodies = off;

INSERT INTO game_private.board_games(id,name,min_players,max_players,turn_seconds,sort)
VALUES ('dropfour','Drop Four',2,2,30,1);

CREATE FUNCTION game_private.board_dropfour_landing(b text, p_col integer) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
begin
  for r in 0..5 loop
    if substr(b,r*7+p_col+1,1)='.' then return r*7+p_col; end if;
  end loop;
  return -1;
end;
$$;

-- The winning cells through p_at, or null.
CREATE FUNCTION game_private.board_dropfour_line(b text, p_at integer) RETURNS integer[]
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  dr constant integer[] := array[0,1,1,1];
  dc constant integer[] := array[1,0,1,-1];
  v_mark text := substr(b,p_at+1,1);
  v_line integer[];
  y integer; x integer;
begin
  for d in 1..4 loop
    v_line := array[p_at];
    for v_sign in 0..1 loop
      for k in 1..3 loop
        y := p_at/7 + dr[d]*k*(1-2*v_sign);
        x := p_at%7 + dc[d]*k*(1-2*v_sign);
        exit when y<0 or y>5 or x<0 or x>6;
        exit when substr(b,y*7+x+1,1)<>v_mark;
        v_line := v_line || (y*7+x);
      end loop;
    end loop;
    if cardinality(v_line)>=4 then
      return (select array_agg(c order by c) from unnest(v_line) c);
    end if;
  end loop;
  return null;
end;
$$;

CREATE FUNCTION game_private.board_dropfour_score(b text, p_mine text) RETURNS integer
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  dr constant integer[] := array[0,1,1,1];
  dc constant integer[] := array[1,0,1,-1];
  mine_value constant integer[] := array[0,1,10,50,100000];
  their_value constant integer[] := array[0,1,10,80,100000];
  v_total integer := 0; a integer; o integer; y integer; x integer; c text;
begin
  for r in 0..5 loop
    for col in 0..6 loop
      for d in 1..4 loop
        continue when r+dr[d]*3>5 or col+dc[d]*3>6 or col+dc[d]*3<0;
        a := 0; o := 0;
        for k in 0..3 loop
          y := r+dr[d]*k; x := col+dc[d]*k;
          c := substr(b,y*7+x+1,1);
          if c=p_mine then a := a+1; elsif c<>'.' then o := o+1; end if;
        end loop;
        if o=0 then v_total := v_total+mine_value[a+1]; end if;
        if a=0 then v_total := v_total-their_value[o+1]; end if;
      end loop;
    end loop;
    if substr(b,r*7+4,1)=p_mine then v_total := v_total+3; end if;
  end loop;
  return v_total;
end;
$$;

CREATE FUNCTION game_private.board_dropfour_init(p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select game_private.board_base(2) || jsonb_build_object('board',repeat('.',42),'last',null,'win',null);
$$;

CREATE FUNCTION game_private.board_dropfour_actors(s jsonb) RETURNS integer[]
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_turn_actors(s); $$;

CREATE FUNCTION game_private.board_dropfour_moves(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select case when (s->>'over')::boolean or p<>(s->>'turn')::integer then '[]'::jsonb else
    coalesce((select jsonb_agg(jsonb_build_object('type','drop','col',c) order by c) from generate_series(0,6) c
      where game_private.board_dropfour_landing(s->>'board',c)>=0),'[]'::jsonb) end;
$$;

CREATE FUNCTION game_private.board_dropfour_apply(s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_board text := s->>'board';
  v_col integer := (m->>'col')::integer;
  v_at integer;
  v_line integer[];
  v_state jsonb;
begin
  v_at := game_private.board_dropfour_landing(v_board,v_col);
  v_board := overlay(v_board placing p::text from v_at+1 for 1);
  v_state := s || jsonb_build_object('board',v_board,'last',v_at);
  v_line := game_private.board_dropfour_line(v_board,v_at);
  if v_line is not null then
    v_state := game_private.board_finish(v_state || jsonb_build_object('win',v_line),p,'four');
  elsif position('.' in v_board)=0 then
    v_state := game_private.board_finish(v_state,null,'full');
  else
    v_state := v_state || jsonb_build_object('turn',1-p);
  end if;
  return jsonb_build_object('state',v_state,'events',
    jsonb_build_array(jsonb_build_object('type','drop','by',p,'col',v_col,'cell',v_at)));
end;
$$;

-- Easy takes a win or blocks a loss, otherwise random. Hard also looks at
-- every reply before choosing.
CREATE FUNCTION game_private.board_dropfour_bot(s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_board text := s->>'board';
  v_mine text := p::text;
  v_theirs text := (1-p)::text;
  v_mark text;
  v_at integer; v_reply integer; v_after text; v_try text;
  v_worst integer; v_top integer := -2147483647;
  v_best jsonb := '[]'::jsonb;
begin
  foreach v_mark in array array[v_mine,v_theirs] loop
    for c in 0..6 loop
      v_at := game_private.board_dropfour_landing(v_board,c);
      if v_at>=0 and game_private.board_dropfour_line(overlay(v_board placing v_mark from v_at+1 for 1),v_at) is not null then
        return jsonb_build_object('type','drop','col',c);
      end if;
    end loop;
  end loop;
  if p_level='easy' then return game_private.board_pick(game_private.board_dropfour_moves(s,p)); end if;
  for c in 0..6 loop
    v_at := game_private.board_dropfour_landing(v_board,c);
    continue when v_at<0;
    v_after := overlay(v_board placing v_mine from v_at+1 for 1);
    v_worst := null;
    for o in 0..6 loop
      v_reply := game_private.board_dropfour_landing(v_after,o);
      continue when v_reply<0;
      v_try := overlay(v_after placing v_theirs from v_reply+1 for 1);
      v_worst := least(v_worst, case when game_private.board_dropfour_line(v_try,v_reply) is not null
        then -100000 else game_private.board_dropfour_score(v_try,v_mine) end);
    end loop;
    v_worst := coalesce(v_worst,game_private.board_dropfour_score(v_after,v_mine));
    if v_worst>v_top then
      v_top := v_worst;
      v_best := jsonb_build_array(jsonb_build_object('type','drop','col',c));
    elsif v_worst=v_top then
      v_best := v_best || jsonb_build_object('type','drop','col',c);
    end if;
  end loop;
  return game_private.board_pick(v_best);
end;
$$;

CREATE FUNCTION game_private.board_dropfour_view(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select s; $$;

CREATE FUNCTION game_private.board_dropfour_remove(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_forfeit_two(s,p); $$;

DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='game_private' and p.proname like 'board\_dropfour\_%'
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end;
$$;

COMMIT;
