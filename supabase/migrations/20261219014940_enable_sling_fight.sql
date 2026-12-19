begin;

update public.game_catalog
set playable = true
where id = 'sling-fight' and contract_version = 2 and capacity = 7;

commit;
