BEGIN;

-- Wild Cards: a card is a color (r y g b) plus a rank (0-9, S skip, R reverse,
-- D draw two), or W (wild) / F (wild draw four). The top of a pile is its last
-- element. Views carry only your own hand and everyone's card counts.
SET local check_function_bodies = off;

INSERT INTO game_private.board_games(id,name,min_players,max_players,turn_seconds,sort)
VALUES ('wildcards','Wild Cards',2,6,30,5);

CREATE FUNCTION game_private.board_wildcards_list(j jsonb) RETURNS text[]
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select coalesce(array_agg(v order by i),'{}') from jsonb_array_elements_text(j) with ordinality x(v,i);
$$;

CREATE FUNCTION game_private.board_wildcards_deck() RETURNS text[]
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare v_deck text[] := '{}'; v_color text; v_rank text;
begin
  foreach v_color in array array['r','y','g','b'] loop
    v_deck := v_deck || (v_color||'0');
    foreach v_rank in array array['1','2','3','4','5','6','7','8','9','S','R','D'] loop
      v_deck := v_deck || (v_color||v_rank) || (v_color||v_rank);
    end loop;
  end loop;
  for i in 1..4 loop v_deck := v_deck || 'W'::text || 'F'::text; end loop;
  return v_deck;
end;
$$;

CREATE FUNCTION game_private.board_wildcards_playable(s jsonb, p integer, p_card text) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare v_top text := s->'discard'->>(jsonb_array_length(s->'discard')-1); v_color text := s->>'color';
begin
  if p_card='W' then return true; end if;
  if p_card='F' then
    return not exists(select 1 from jsonb_array_elements_text(s->'hands'->p) c
      where c not in ('W','F') and left(c,1)=v_color);
  end if;
  return left(p_card,1)=v_color or (v_top not in ('W','F') and substr(p_card,2,1)=substr(v_top,2,1));
end;
$$;

-- Draws p_count cards into one hand, reshuffling the discards under the top
-- card when the pile runs out.
CREATE FUNCTION game_private.board_wildcards_take(INOUT s jsonb, p integer, p_count integer, INOUT events jsonb, OUT drawn integer)
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_deck text[] := game_private.board_wildcards_list(s->'deck');
  v_discard text[] := game_private.board_wildcards_list(s->'discard');
  v_hand text[] := game_private.board_wildcards_list(s->'hands'->p);
begin
  drawn := 0;
  for i in 1..p_count loop
    if cardinality(v_deck)=0 then
      exit when cardinality(v_discard)<2;
      v_deck := game_private.board_shuffle(v_discard[1:cardinality(v_discard)-1]);
      v_discard := v_discard[cardinality(v_discard):cardinality(v_discard)];
      events := events || '{"type":"reshuffle"}'::jsonb;
    end if;
    v_hand := v_hand || v_deck[cardinality(v_deck)];
    v_deck := v_deck[1:cardinality(v_deck)-1];
    drawn := drawn+1;
  end loop;
  s := s || jsonb_build_object('deck',to_jsonb(v_deck),'discard',to_jsonb(v_discard));
  s := jsonb_set(s,array['hands',p::text],to_jsonb(v_hand));
end;
$$;

CREATE FUNCTION game_private.board_wildcards_deal(INOUT s jsonb, p_start integer, INOUT events jsonb)
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_deck text[] := game_private.board_shuffle(game_private.board_wildcards_deck());
  v_hands jsonb := '[]'::jsonb;
  v_first text;
  v_from integer;
  v_rank text;
  v_take record;
begin
  for p in 0..(s->>'n')::integer-1 loop
    if (s->'out'->>p)::boolean then
      v_hands := v_hands || '[[]]'::jsonb;
    else
      v_hands := v_hands || jsonb_build_array(to_jsonb(v_deck[cardinality(v_deck)-6:cardinality(v_deck)]));
      v_deck := v_deck[1:cardinality(v_deck)-7];
    end if;
  end loop;
  while v_deck[cardinality(v_deck)]='F' loop v_deck := game_private.board_shuffle(v_deck); end loop;
  v_first := v_deck[cardinality(v_deck)];
  v_deck := v_deck[1:cardinality(v_deck)-1];
  v_from := case when (s->'out'->>p_start)::boolean then game_private.board_next(s,p_start,1,1) else p_start end;
  s := s || jsonb_build_object('hands',v_hands,'deck',to_jsonb(v_deck),'discard',jsonb_build_array(v_first),
    'dir',1,'drawn',null,'catch',null,'turn',v_from,
    'color',case when v_first in ('W','F') then null else left(v_first,1) end);
  events := events || jsonb_build_object('type','deal','round',(s->>'round')::integer,'card',v_first);
  v_rank := substr(v_first,2,1);
  if v_rank='S' or (v_rank='R' and game_private.board_active(s)=2) then
    s := s || jsonb_build_object('turn',game_private.board_next(s,v_from,1,1));
  elsif v_rank='R' then
    s := s || jsonb_build_object('dir',-1,'turn',game_private.board_next(s,v_from,-1,1));
  elsif v_rank='D' then
    select * into v_take from game_private.board_wildcards_take(s,v_from,2,events);
    s := v_take.s;
    events := v_take.events || jsonb_build_object('type','draw','by',v_from,'count',v_take.drawn);
    s := s || jsonb_build_object('turn',game_private.board_next(s,v_from,1,1));
  end if;
end;
$$;

CREATE FUNCTION game_private.board_wildcards_init(p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select (game_private.board_wildcards_deal(game_private.board_base(p_n) || jsonb_build_object(
    'rounds',case when p_settings->>'rounds'='3' then 3 else 1 end,'round',1,
    'wins',(select jsonb_agg(0) from generate_series(1,p_n))), 0, '[]'::jsonb)).s;
$$;

CREATE FUNCTION game_private.board_wildcards_actors(s jsonb) RETURNS integer[]
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_turn_actors(s); $$;

-- The play moves for one card: four of them for a wild, one per color.
CREATE FUNCTION game_private.board_wildcards_plays(p_card text) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select case when p_card in ('W','F') then
    (select jsonb_agg(jsonb_build_object('type','play','card',p_card,'color',c)) from unnest(array['r','y','g','b']) c)
    else jsonb_build_array(jsonb_build_object('type','play','card',p_card)) end;
$$;

CREATE FUNCTION game_private.board_wildcards_moves(s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_list jsonb := '[]'::jsonb;
  v_card text;
  v_usable boolean := false;
begin
  if (s->>'over')::boolean or (s->'out'->>p)::boolean then return v_list; end if;
  if p=(s->>'turn')::integer then
    if s->>'color' is null then
      select jsonb_agg(jsonb_build_object('type','choose','color',c)) into v_list from unnest(array['r','y','g','b']) c;
    elsif s->>'drawn' is not null then
      if game_private.board_wildcards_playable(s,p,s->>'drawn') then v_list := game_private.board_wildcards_plays(s->>'drawn'); end if;
      v_list := v_list || '{"type":"pass"}'::jsonb;
    else
      for v_card in select distinct c from jsonb_array_elements_text(s->'hands'->p) c loop
        if game_private.board_wildcards_playable(s,p,v_card) then
          v_usable := true;
          v_list := v_list || game_private.board_wildcards_plays(v_card);
        end if;
      end loop;
      if not v_usable then v_list := v_list || '{"type":"draw"}'::jsonb; end if;
    end if;
  end if;
  if s->>'catch' is not null and (s->>'catch')::integer<>p then v_list := v_list || '{"type":"catch"}'::jsonb; end if;
  return v_list;
end;
$$;

CREATE FUNCTION game_private.board_wildcards_apply(s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_state jsonb := s;
  v_events jsonb := '[]'::jsonb;
  v_type text := m->>'type';
  v_card text := m->>'card';
  v_color text;
  v_hand text[];
  v_at integer;
  v_offender integer;
  v_victim integer;
  v_rank text;
  v_dir integer := (s->>'dir')::integer;
  v_steps integer := 1;
  v_wins integer;
  v_round integer;
  v_take record;
begin
  if v_type='catch' then
    v_offender := (s->>'catch')::integer;
    v_state := v_state || '{"catch":null}'::jsonb;
    v_events := jsonb_build_array(jsonb_build_object('type','catch','by',p,'target',v_offender));
    select * into v_take from game_private.board_wildcards_take(v_state,v_offender,2,v_events);
    return jsonb_build_object('state',v_take.s,'events',
      v_take.events || jsonb_build_object('type','draw','by',v_offender,'count',v_take.drawn));
  end if;
  if v_type='choose' then
    return jsonb_build_object('state',v_state || jsonb_build_object('color',m->>'color'),
      'events',jsonb_build_array(jsonb_build_object('type','choose','by',p,'color',m->>'color')));
  end if;
  v_state := v_state || '{"catch":null}'::jsonb;
  if v_type='draw' then
    select * into v_take from game_private.board_wildcards_take(v_state,p,1,v_events);
    v_state := v_take.s;
    v_events := v_take.events || jsonb_build_object('type','draw','by',p,'count',v_take.drawn);
    v_card := v_state->'hands'->p->>(jsonb_array_length(v_state->'hands'->p)-1);
    if v_take.drawn>0 and game_private.board_wildcards_playable(v_state,p,v_card) then
      v_state := v_state || jsonb_build_object('drawn',v_card);
    else
      v_state := v_state || jsonb_build_object('turn',game_private.board_next(v_state,p,v_dir,1));
    end if;
    return jsonb_build_object('state',v_state,'events',v_events);
  end if;
  if v_type='pass' then
    return jsonb_build_object('state',v_state || jsonb_build_object('drawn',null,'turn',game_private.board_next(v_state,p,v_dir,1)),
      'events',jsonb_build_array(jsonb_build_object('type','pass','by',p)));
  end if;

  v_hand := game_private.board_wildcards_list(v_state->'hands'->p);
  v_at := array_position(v_hand,v_card);
  v_hand := v_hand[1:v_at-1] || v_hand[v_at+1:cardinality(v_hand)];
  v_color := case when v_card in ('W','F') then m->>'color' else left(v_card,1) end;
  v_state := jsonb_set(v_state,array['hands',p::text],to_jsonb(v_hand));
  v_state := v_state || jsonb_build_object('discard',(v_state->'discard') || to_jsonb(v_card),'color',v_color,'drawn',null);
  v_events := jsonb_build_array(jsonb_build_object('type','play','by',p,'card',v_card,'color',v_color));
  if cardinality(v_hand)=1 then
    if coalesce((m->>'last')::boolean,false) then v_events := v_events || jsonb_build_object('type','last_card','by',p);
    else v_state := v_state || jsonb_build_object('catch',p);
    end if;
  end if;
  if cardinality(v_hand)=0 then
    v_round := (v_state->>'round')::integer;
    v_wins := (v_state->'wins'->>p)::integer+1;
    v_state := jsonb_set(v_state,array['wins',p::text],to_jsonb(v_wins));
    v_events := v_events || jsonb_build_object('type','round_won','by',p,'round',v_round);
    if v_wins >= (case when (v_state->>'rounds')::integer=3 then 2 else 1 end) then
      v_state := game_private.board_finish(v_state,p,'hand_empty');
    else
      v_state := v_state || jsonb_build_object('round',v_round+1);
      select * into v_take from game_private.board_wildcards_deal(v_state, v_round % (v_state->>'n')::integer, v_events);
      v_state := v_take.s;
      v_events := v_take.events;
    end if;
    return jsonb_build_object('state',v_state,'events',v_events);
  end if;
  v_rank := case when v_card='W' then '' when v_card='F' then 'F' else substr(v_card,2,1) end;
  if v_rank='R' then
    if game_private.board_active(v_state)=2 then v_steps := 2;
    else
      v_dir := -v_dir;
      v_state := v_state || jsonb_build_object('dir',v_dir);
    end if;
  elsif v_rank='S' then v_steps := 2;
  elsif v_rank in ('D','F') then
    v_victim := game_private.board_next(v_state,p,v_dir,1);
    select * into v_take from game_private.board_wildcards_take(v_state,v_victim,case when v_rank='D' then 2 else 4 end,v_events);
    v_state := v_take.s;
    v_events := v_take.events || jsonb_build_object('type','draw','by',v_victim,'count',v_take.drawn);
    v_steps := 2;
  end if;
  v_state := v_state || jsonb_build_object('turn',game_private.board_next(v_state,p,v_dir,v_steps));
  return jsonb_build_object('state',v_state,'events',v_events);
end;
$$;

CREATE FUNCTION game_private.board_wildcards_color(p_hand text[]) RETURNS text
LANGUAGE sql SET search_path TO '' AS $$
  with counts as (
    select c, (select count(*) from unnest(p_hand) h where h not in ('W','F') and left(h,1)=c) as n
    from unnest(array['r','y','g','b']) c
  ), best as (
    select array_agg(c) as colors from counts where n=(select max(n) from counts)
  )
  select colors[game_private.board_rand(cardinality(colors))+1] from best;
$$;

-- Easy plays any legal card. Hard sheds high and action cards, picks its most
-- common color and catches missed calls. Bots always call their last card.
CREATE FUNCTION game_private.board_wildcards_bot(s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_list jsonb := game_private.board_wildcards_moves(s,p);
  v_turn jsonb;
  v_move jsonb;
  v_best text;
  v_hand text[] := game_private.board_wildcards_list(s->'hands'->p);
  v_at integer;
begin
  if p_level='hard' and v_list @> '[{"type":"catch"}]'::jsonb then return '{"type":"catch"}'::jsonb; end if;
  select coalesce(jsonb_agg(x),'[]'::jsonb) into v_turn from jsonb_array_elements(v_list) x where x->>'type'<>'catch';
  if p_level='easy' then
    v_move := game_private.board_pick(v_turn);
    return case when v_move->>'type'='play' then v_move || '{"last":true}'::jsonb else v_move end;
  end if;
  if v_turn->0->>'type'='choose' then
    return jsonb_build_object('type','choose','color',game_private.board_wildcards_color(v_hand));
  end if;
  select x->>'card' into v_best from jsonb_array_elements(v_turn) x where x->>'type'='play'
    order by case when x->>'card'='F' then 50 when x->>'card'='W' then 40
      when substr(x->>'card',2,1) in ('S','R','D') then 20 else substr(x->>'card',2,1)::integer end desc limit 1;
  if v_best is null then return v_turn->0; end if;
  if v_best not in ('W','F') then return jsonb_build_object('type','play','card',v_best,'last',true); end if;
  v_at := array_position(v_hand,v_best);
  return jsonb_build_object('type','play','card',v_best,'last',true,
    'color',game_private.board_wildcards_color(v_hand[1:v_at-1] || v_hand[v_at+1:cardinality(v_hand)]));
end;
$$;

CREATE FUNCTION game_private.board_wildcards_view(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select (s - 'hands' - 'deck' - 'discard' - 'drawn') || jsonb_build_object(
    'hand', s->'hands'->p,
    'counts', (select jsonb_agg(jsonb_array_length(h) order by i) from jsonb_array_elements(s->'hands') with ordinality x(h,i)),
    'top', s->'discard'->>(jsonb_array_length(s->'discard')-1),
    'drawn', case when p=(s->>'turn')::integer then s->>'drawn' end,
    'deck', jsonb_array_length(s->'deck'));
$$;

-- A leaver's hand goes back into the pile and play continues without them.
CREATE FUNCTION game_private.board_wildcards_remove(s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_state jsonb := jsonb_set(s,array['out',p::text],'true'::jsonb);
  v_hand text[] := game_private.board_wildcards_list(s->'hands'->p);
  v_winner integer;
begin
  if cardinality(v_hand)>0 then
    v_state := v_state || jsonb_build_object('deck',
      to_jsonb(game_private.board_shuffle(game_private.board_wildcards_list(s->'deck') || v_hand)));
  end if;
  v_state := jsonb_set(v_state,array['hands',p::text],'[]'::jsonb);
  if v_state->>'catch'=p::text then v_state := v_state || '{"catch":null}'::jsonb; end if;
  if game_private.board_active(v_state)<2 then
    select i into v_winner from generate_series(0,(s->>'n')::integer-1) i where not (v_state->'out'->>i)::boolean limit 1;
    v_state := game_private.board_finish(v_state,v_winner,'forfeit');
  elsif (s->>'turn')::integer=p then
    v_state := v_state || jsonb_build_object('drawn',null,'turn',game_private.board_next(v_state,p,(s->>'dir')::integer,1));
  end if;
  return jsonb_build_object('state',v_state,'events',jsonb_build_array(jsonb_build_object('type','left','by',p)));
end;
$$;

DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='game_private' and p.proname like 'board\_wildcards\_%'
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end;
$$;

COMMIT;
