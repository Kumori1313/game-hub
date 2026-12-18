-- Turn Don't Jinx Larry on. Leave this migration out to roll out later, or set
-- the row back to false. The hub also needs VITE_ENABLE_JINX_LARRY=true.
update public.game_catalog
set playable = true
where id = 'jinx-larry';
