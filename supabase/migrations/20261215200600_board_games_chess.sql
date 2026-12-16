BEGIN;

-- Chess, full rules. Square 0 is a8. Inside these functions the board is
-- integer[64] (1 P, 2 N, 3 B, 4 R, 5 Q, 6 K; negative is black) and a move is
-- from*1000 + to*10 + promotion (1 q, 2 r, 3 b, 4 n).
SET local check_function_bodies = off;

INSERT INTO game_private.board_games(id,name,min_players,max_players,turn_seconds,sort)
VALUES ('chess','Chess',2,2,120,3);

CREATE FUNCTION game_private.board_chess_parse(t text) RETURNS integer[]
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare b integer[] := array_fill(0,array[64]); c text;
begin
  for i in 1..64 loop
    c := substr(t,i,1);
    continue when c='.';
    b[i] := position(lower(c) in 'pnbrqk') * case when c=upper(c) then 1 else -1 end;
  end loop;
  return b;
end;
$$;

CREATE FUNCTION game_private.board_chess_text(b integer[]) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select string_agg(case when v=0 then '.' when v>0 then upper(substr('pnbrqk',v,1)) else substr('pnbrqk',-v,1) end, '' order by i)
  from unnest(b) with ordinality x(v,i);
$$;

CREATE FUNCTION game_private.board_chess_attacked(b integer[], p_at integer, p_by integer) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  kr constant integer[] := array[-2,-2,-1,-1,1,1,2,2];
  kc constant integer[] := array[-1,1,-2,2,-2,2,-1,1];
  dr constant integer[] := array[-1,-1,1,1,-1,1,0,0];
  dc constant integer[] := array[-1,1,-1,1,0,0,-1,1];
  r integer := p_at/8; c integer := p_at%8;
  s integer := case when p_by=0 then 1 else -1 end;
  y integer; x integer; v integer;
begin
  y := r+s;
  if y between 0 and 7 then
    if c>0 and b[y*8+c]=s then return true; end if;
    if c<7 and b[y*8+c+2]=s then return true; end if;
  end if;
  for i in 1..8 loop
    y := r+kr[i]; x := c+kc[i];
    if y between 0 and 7 and x between 0 and 7 and b[y*8+x+1]=2*s then return true; end if;
  end loop;
  for i in 1..8 loop
    y := r; x := c;
    for k in 1..7 loop
      y := y+dr[i]; x := x+dc[i];
      exit when y<0 or y>7 or x<0 or x>7;
      v := b[y*8+x+1]*s;
      continue when v=0;
      if v=5 or (k=1 and v=6) or (i<=4 and v=3) or (i>4 and v=4) then return true; end if;
      exit;
    end loop;
  end loop;
  return false;
end;
$$;

CREATE FUNCTION game_private.board_chess_pseudo(b integer[], p integer, p_castle text, p_ep integer) RETURNS integer[]
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  kr constant integer[] := array[-2,-2,-1,-1,1,1,2,2];
  kc constant integer[] := array[-1,1,-2,2,-2,2,-1,1];
  dr constant integer[] := array[-1,-1,1,1,-1,1,0,0];
  dc constant integer[] := array[-1,1,-1,1,0,0,-1,1];
  s integer := case when p=0 then 1 else -1 end;
  list integer[] := '{}';
  r integer; c integer; y integer; x integer; k integer; t integer; home integer;
begin
  for f in 0..63 loop
    k := b[f+1]*s;
    continue when k<=0;
    r := f/8; c := f%8;
    if k=1 then
      y := r-s;
      t := y*8+c;
      if b[t+1]=0 then
        if t<8 or t>=56 then list := list || array[f*1000+t*10+1,f*1000+t*10+2,f*1000+t*10+3,f*1000+t*10+4];
        else list := list || (f*1000+t*10);
        end if;
        if r=(case when p=0 then 6 else 1 end) and b[(r-2*s)*8+c+1]=0 then list := list || (f*1000+((r-2*s)*8+c)*10); end if;
      end if;
      for i in 0..1 loop
        x := c+2*i-1;
        continue when x<0 or x>7;
        t := y*8+x;
        if b[t+1]*s<0 or t=p_ep then
          if t<8 or t>=56 then list := list || array[f*1000+t*10+1,f*1000+t*10+2,f*1000+t*10+3,f*1000+t*10+4];
          else list := list || (f*1000+t*10);
          end if;
        end if;
      end loop;
    elsif k=2 or k=6 then
      for i in 1..8 loop
        if k=2 then y := r+kr[i]; x := c+kc[i]; else y := r+dr[i]; x := c+dc[i]; end if;
        if y between 0 and 7 and x between 0 and 7 and b[y*8+x+1]*s<=0 then list := list || (f*1000+(y*8+x)*10); end if;
      end loop;
      if k=6 then
        home := case when p=0 then 60 else 4 end;
        if f=home and not game_private.board_chess_attacked(b,home,1-p) then
          if position(case when p=0 then 'K' else 'k' end in p_castle)>0 and b[home+2]=0 and b[home+3]=0 and b[home+4]=4*s
             and not game_private.board_chess_attacked(b,home+1,1-p) and not game_private.board_chess_attacked(b,home+2,1-p) then
            list := list || (f*1000+(home+2)*10);
          end if;
          if position(case when p=0 then 'Q' else 'q' end in p_castle)>0 and b[home]=0 and b[home-1]=0 and b[home-2]=0 and b[home-3]=4*s
             and not game_private.board_chess_attacked(b,home-1,1-p) and not game_private.board_chess_attacked(b,home-2,1-p) then
            list := list || (f*1000+(home-2)*10);
          end if;
        end if;
      end if;
    else
      for i in 1..8 loop
        continue when (k=3 and i>4) or (k=4 and i<=4);
        y := r; x := c;
        loop
          y := y+dr[i]; x := x+dc[i];
          exit when y<0 or y>7 or x<0 or x>7;
          t := y*8+x;
          exit when b[t+1]*s>0;
          list := list || (f*1000+t*10);
          exit when b[t+1]<>0;
        end loop;
      end loop;
    end if;
  end loop;
  return list;
end;
$$;

-- The board after a move, including castling, en passant and promotion.
CREATE FUNCTION game_private.board_chess_shift(b integer[], p_move integer, p_ep integer) RETURNS integer[]
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  f integer := p_move/1000; t integer := (p_move%1000)/10; q integer := p_move%10;
  v integer := b[p_move/1000+1];
  n integer[] := b;
begin
  n[f+1] := 0;
  n[t+1] := case q when 0 then v else (array[5,4,3,2])[q] * sign(v)::integer end;
  if abs(v)=1 and t=p_ep then n[t+1+8*sign(v)::integer] := 0; end if;
  if abs(v)=6 and abs(t-f)=2 then
    if t>f then n[f+2] := n[f+4]; n[f+4] := 0;
    else n[f] := n[f-3]; n[f-3] := 0;
    end if;
  end if;
  return n;
end;
$$;

CREATE FUNCTION game_private.board_chess_legal(b integer[], p integer, p_castle text, p_ep integer) RETURNS integer[]
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  s integer := case when p=0 then 1 else -1 end;
  list integer[] := '{}';
  m integer; king integer;
begin
  king := array_position(b,6*s)-1;
  foreach m in array game_private.board_chess_pseudo(b,p,p_castle,p_ep) loop
    if not game_private.board_chess_attacked(game_private.board_chess_shift(b,m,p_ep),
        case when m/1000=king then (m%1000)/10 else king end, 1-p) then
      list := list || m;
    end if;
  end loop;
  return list;
end;
$$;

CREATE FUNCTION game_private.board_chess_json(p_move integer) RETURNS jsonb
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select jsonb_build_object('type','move','from',p_move/1000,'to',(p_move%1000)/10) ||
    case when p_move%10=0 then '{}'::jsonb else jsonb_build_object('promo',substr('qrbn',p_move%10,1)) end;
$$;

CREATE FUNCTION game_private.board_chess_name(p_square integer) RETURNS text
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select substr('abcdefgh',p_square%8+1,1) || (8-p_square/8)::text;
$$;

CREATE FUNCTION game_private.board_chess_insufficient(b integer[]) RETURNS boolean
LANGUAGE sql IMMUTABLE SET search_path TO '' AS $$
  select case
    when count(*)=0 then true
    when count(*)=1 then bool_and(abs(v) in (2,3))
    else bool_and(abs(v)=3) and count(distinct ((i-1)/8+(i-1)%8)%2)=1 end
  from unnest(b) with ordinality x(v,i) where v<>0 and abs(v)<>6;
$$;

CREATE FUNCTION game_private.board_chess_init(p_n integer, p_settings jsonb) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$
  select game_private.board_base(2) || jsonb_build_object('board',b,'castle','KQkq','ep',-1,'half',0,
    'seen',jsonb_build_object(b||'0KQkq|-1',1),'offer',null,'check',false,'last',null)
  from (values ('rnbqkbnrpppppppp................................PPPPPPPPRNBQKBNR')) v(b);
$$;

CREATE FUNCTION game_private.board_chess_actors(s jsonb) RETURNS integer[]
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_turn_actors(s); $$;

CREATE FUNCTION game_private.board_chess_moves(s jsonb, p integer) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare v_list jsonb := '[]'::jsonb;
begin
  if (s->>'over')::boolean then return v_list; end if;
  if p=(s->>'turn')::integer then
    select coalesce(jsonb_agg(game_private.board_chess_json(m) order by i),'[]'::jsonb) into v_list
      from unnest(game_private.board_chess_legal(game_private.board_chess_parse(s->>'board'),p,s->>'castle',(s->>'ep')::integer))
      with ordinality x(m,i);
  end if;
  v_list := v_list || '{"type":"resign"}'::jsonb;
  if s->>'offer'=(1-p)::text then v_list := v_list || '{"type":"accept_draw"}'::jsonb;
  elsif s->>'offer' is distinct from p::text then v_list := v_list || '{"type":"offer_draw"}'::jsonb;
  end if;
  return v_list;
end;
$$;

CREATE FUNCTION game_private.board_chess_apply(s jsonb, p integer, m jsonb) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  v_type text := m->>'type';
  b integer[];
  n integer[];
  v_legal integer[];
  v_from integer; v_to integer; v_promo integer; v_code integer;
  v_piece integer; v_captured integer;
  v_castle text := s->>'castle';
  v_ep integer := (s->>'ep')::integer;
  v_next_ep integer := -1;
  v_half integer;
  v_text text;
  v_seen jsonb;
  v_key text;
  v_count integer;
  v_check boolean;
  v_replies integer;
  v_san text;
  v_rivals integer[];
  v_state jsonb;
  v_offer integer := (s->>'offer')::integer;
begin
  if v_type='resign' then
    return jsonb_build_object('state',game_private.board_finish(s,1-p,'resign'),
      'events',jsonb_build_array(jsonb_build_object('type','resign','by',p)));
  end if;
  if v_type='offer_draw' then
    return jsonb_build_object('state',s || jsonb_build_object('offer',p),
      'events',jsonb_build_array(jsonb_build_object('type','offer_draw','by',p)));
  end if;
  if v_type='accept_draw' then
    return jsonb_build_object('state',game_private.board_finish(s,null,'agreement'),
      'events',jsonb_build_array(jsonb_build_object('type','accept_draw','by',p)));
  end if;
  b := game_private.board_chess_parse(s->>'board');
  v_from := (m->>'from')::integer; v_to := (m->>'to')::integer;
  v_promo := coalesce(position(m->>'promo' in 'qrbn'),0);
  v_code := v_from*1000+v_to*10+v_promo;
  v_piece := b[v_from+1];
  v_captured := case when b[v_to+1]<>0 then b[v_to+1] when abs(v_piece)=1 and v_to=v_ep then -v_piece else 0 end;
  v_legal := game_private.board_chess_legal(b,p,v_castle,v_ep);

  -- Notation, which needs the position before the move.
  if abs(v_piece)=6 and abs(v_to-v_from)=2 then
    v_san := case when v_to>v_from then 'O-O' else 'O-O-O' end;
  elsif abs(v_piece)=1 then
    v_san := case when v_captured<>0 then left(game_private.board_chess_name(v_from),1)||'x' else '' end
      || game_private.board_chess_name(v_to)
      || case when v_promo>0 then '='||upper(m->>'promo') else '' end;
  else
    select coalesce(array_agg(x/1000),'{}') into v_rivals from unnest(v_legal) x
      where (x%1000)/10=v_to and x/1000<>v_from and b[x/1000+1]=v_piece;
    v_san := upper(substr('pnbrqk',abs(v_piece),1));
    if cardinality(v_rivals)>0 then
      if not exists(select 1 from unnest(v_rivals) x where x%8=v_from%8) then
        v_san := v_san || left(game_private.board_chess_name(v_from),1);
      elsif not exists(select 1 from unnest(v_rivals) x where x/8=v_from/8) then
        v_san := v_san || substr(game_private.board_chess_name(v_from),2);
      else
        v_san := v_san || game_private.board_chess_name(v_from);
      end if;
    end if;
    v_san := v_san || case when v_captured<>0 then 'x' else '' end || game_private.board_chess_name(v_to);
  end if;

  n := game_private.board_chess_shift(b,v_code,v_ep);
  if v_piece=6 then v_castle := translate(v_castle,'KQ',''); end if;
  if v_piece=-6 then v_castle := translate(v_castle,'kq',''); end if;
  if 63 in (v_from,v_to) then v_castle := replace(v_castle,'K',''); end if;
  if 56 in (v_from,v_to) then v_castle := replace(v_castle,'Q',''); end if;
  if 7 in (v_from,v_to) then v_castle := replace(v_castle,'k',''); end if;
  if 0 in (v_from,v_to) then v_castle := replace(v_castle,'q',''); end if;
  if abs(v_piece)=1 and abs(v_to-v_from)=16
     and ((v_to%8>0 and n[v_to]=-v_piece) or (v_to%8<7 and n[v_to+2]=-v_piece)) then
    v_next_ep := (v_from+v_to)/2;
  end if;
  v_half := case when v_captured<>0 or abs(v_piece)=1 then 0 else (s->>'half')::integer+1 end;
  if v_offer is not null and v_offer<>p then v_offer := null; end if;
  v_text := game_private.board_chess_text(n);
  v_seen := case when v_half=0 then '{}'::jsonb else s->'seen' end;
  v_key := v_text || (1-p)::text || v_castle || '|' || v_next_ep::text;
  v_count := coalesce((v_seen->>v_key)::integer,0)+1;
  v_check := game_private.board_chess_attacked(n,array_position(n,case when p=0 then -6 else 6 end)-1,p);
  v_replies := cardinality(game_private.board_chess_legal(n,1-p,v_castle,v_next_ep));
  v_state := s || jsonb_build_object('board',v_text,'castle',v_castle,'ep',v_next_ep,'half',v_half,'turn',1-p,
    'last',jsonb_build_array(v_from,v_to),'offer',v_offer,'check',v_check,
    'seen',v_seen || jsonb_build_object(v_key,v_count));
  if v_replies=0 then
    v_state := game_private.board_finish(v_state,case when v_check then p end,case when v_check then 'checkmate' else 'stalemate' end);
  elsif game_private.board_chess_insufficient(n) then
    v_state := game_private.board_finish(v_state,null,'insufficient');
  elsif v_half>=100 then
    v_state := game_private.board_finish(v_state,null,'fifty_moves');
  elsif v_count>=3 then
    v_state := game_private.board_finish(v_state,null,'repetition');
  end if;
  if v_check then v_san := v_san || case when v_replies>0 then '+' else '#' end; end if;
  return jsonb_build_object('state',v_state,'events',jsonb_build_array(jsonb_build_object(
    'type','move','by',p,'from',v_from,'to',v_to,'promo',m->>'promo',
    'captured',case when v_captured<>0 then case when v_captured>0 then upper(substr('pnbrqk',v_captured,1)) else substr('pnbrqk',-v_captured,1) end end,
    'san',v_san)));
end;
$$;

-- Material and position, from p_me's side.
CREATE FUNCTION game_private.board_chess_evaluate(b integer[], p_me integer) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE SET search_path TO '' AS $$
declare
  worth constant integer[] := array[100,320,330,500,900,0];
  v integer; k integer; r integer; c integer; center numeric; value numeric; total numeric := 0;
begin
  for i in 0..63 loop
    v := b[i+1];
    continue when v=0;
    k := abs(v); r := i/8; c := i%8;
    center := 6 - abs(2*r-7)/2.0 - abs(2*c-7)/2.0;
    value := worth[k];
    if k=1 then value := value + (case when v>0 then 6-r else r-1 end)*6 + center*2;
    elsif k in (2,3) then value := value + center*8;
    elsif k=5 then value := value + center*2;
    elsif k=6 then value := value - center*6;
    end if;
    total := total + case when (v>0) = (p_me=0) then value else -value end;
  end loop;
  return total;
end;
$$;

-- Easy takes free or winning captures, otherwise moves at random. Hard looks
-- two plies ahead and settles for one if it runs out of time.
CREATE FUNCTION game_private.board_chess_bot(s jsonb, p integer, p_level text) RETURNS jsonb
LANGUAGE plpgsql SET search_path TO '' AS $$
declare
  worth constant integer[] := array[100,320,330,500,900,0];
  b integer[] := game_private.board_chess_parse(s->>'board');
  n integer[];
  v_castle text := s->>'castle';
  v_ep integer := (s->>'ep')::integer;
  v_legal integer[];
  v_order integer[];
  v_replies integer[];
  v_best integer[] := '{}';
  m integer; reply integer; t integer; gain integer; v_free integer; v_free_gain integer := 0;
  v_worst numeric; v_top numeric := -1e12;
  v_start timestamptz := clock_timestamp();
  v_shallow boolean := false;
begin
  -- A bot accepts a draw offer only when it is clearly behind.
  if s->>'offer'=(1-p)::text and
     game_private.board_chess_evaluate(b,p) < -250 then
    return '{"type":"accept_draw"}'::jsonb;
  end if;
  v_legal := game_private.board_chess_legal(b,p,v_castle,v_ep);
  if p_level='easy' then
    foreach m in array v_legal loop
      t := (m%1000)/10;
      continue when b[t+1]=0;
      gain := worth[abs(b[t+1])];
      if gain>v_free_gain and (gain>worth[abs(b[m/1000+1])]
         or not game_private.board_chess_attacked(game_private.board_chess_shift(b,m,v_ep),t,1-p)) then
        v_free := m; v_free_gain := gain;
      end if;
    end loop;
    return game_private.board_chess_json(coalesce(v_free,v_legal[game_private.board_rand(cardinality(v_legal))+1]));
  end if;
  select array_agg(x order by case when b[(x%1000)/10+1]=0 then 0 else worth[abs(b[(x%1000)/10+1])] end desc)
    into v_order from unnest(v_legal) x;
  foreach m in array v_order loop
    n := game_private.board_chess_shift(b,m,v_ep);
    v_shallow := v_shallow or clock_timestamp()-v_start > interval '1.2 seconds';
    if v_shallow then
      v_worst := game_private.board_chess_evaluate(n,p);
    else
      v_replies := game_private.board_chess_legal(n,1-p,v_castle,-1);
      if cardinality(v_replies)=0 then
        v_worst := case when game_private.board_chess_attacked(n,array_position(n,case when p=0 then -6 else 6 end)-1,p)
          then 1000000 else 0 end;
      else
        v_worst := 1e12;
        foreach reply in array v_replies loop
          v_worst := least(v_worst,game_private.board_chess_evaluate(game_private.board_chess_shift(n,reply,-1),p));
          exit when v_worst<v_top;
        end loop;
      end if;
    end if;
    if v_worst>v_top then v_top := v_worst; v_best := array[m];
    elsif v_worst=v_top then v_best := v_best || m;
    end if;
  end loop;
  return game_private.board_chess_json(v_best[game_private.board_rand(cardinality(v_best))+1]);
end;
$$;

CREATE FUNCTION game_private.board_chess_view(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select s - 'seen'; $$;

CREATE FUNCTION game_private.board_chess_remove(s jsonb, p integer) RETURNS jsonb
LANGUAGE sql SET search_path TO '' AS $$ select game_private.board_forfeit_two(s,p); $$;

DO $$
declare f regprocedure;
begin
  for f in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='game_private' and p.proname like 'board\_chess\_%'
  loop execute format('revoke all on function %s from public, anon, authenticated', f); end loop;
end;
$$;

COMMIT;
