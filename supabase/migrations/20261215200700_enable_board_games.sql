-- Turn Board Game Night and its six games on. Leave this migration out to roll
-- out later, or set single rows of board_games back to false.
update game_private.board_games set playable = true;
update public.game_catalog set playable = true where id = 'board-games';
