# Board Game Night

Game Hub opens Board Game Night lobbies at `/game-hub/?game=board-games`. One lobby holds six games: Drop Four, Checkers, Chess, Fleet Command, Wild Cards (2–6 players) and Ludo (2–4). The host chooses 2 to 6 seats and a public or code-only lobby, then picks the game, the turn timer (none, 30 s, 45 s, 60 s or 2 min) and, for Wild Cards, one round or best of 3. Easy and Hard bots can fill empty seats; a match needs at least one person. After a match everyone can agree to play again, or the host can change the game without rebuilding the lobby. The match view is served from the game's own site, [Board Game Night on GitHub Pages](https://vortezler.github.io/board-games/).

Vortezler's client is MIT licensed and all art is original SVG and CSS; sounds are synthesized. [Source and notices](https://github.com/Vortezler/board-games/blob/main/THIRD_PARTY.md)

## Server-owned rules

No browser runs a match. Rules, dice, shuffles, hidden hands and fleets, timers and bots live in the `20261215200*` migrations:

| Migration | Holds |
| --- | --- |
| `…200000_board_games_core` | Catalog row, tables, room adapter, dispatch branch, the five RPCs, bot and timer framework |
| `…200100` to `…200600` | One engine each: Drop Four, Checkers, Fleet Command, Wild Cards, Ludo, Chess |
| `…200700_enable_board_games` | Enables the six games and the catalog row |

Tables are in `game_private` with no browser grant. The RPCs are `create_board_room`, `board_view`, `board_configure`, `board_bot` and `board_action`. Each validates the Auth session and membership and holds the lobby row lock; gameplay also needs a live connection lease and the current revision. `board_action` accepts only a move that equals one of the server's legal moves for that player (fleet placements are validated separately). A stale revision returns the fresh view with `stale: true` and is never replayed. Fleet placement and Catch accept an older revision of the same game, because they do not depend on what else changed. Randomness uses `extensions.gen_random_bytes`.

`board_view` returns only the caller's view: their own hand or fleet, public state, their legal moves when it is their turn, events after `p_since`, the deadline and the server time. An opponent's hand, fleet and the deck order never appear in a view, event or error.

The core migration does not copy `dispatch_room_game`. It renames the existing function to `dispatch_room_game_before_board_games` and adds a new one that handles `board-games` and passes every other game through, so games merged before it keep their branches. **A migration applied after it must not replace `dispatch_room_game` without keeping the `board-games` branch.** A migration with an older timestamp that replaces the function and has not yet been applied to a project must be applied first, or re-timestamped.

## Clocks and departures

A timeout plays a random legal move for the whole turn; two in a row forfeit that player. Unplaced fleets are placed at random after 60 s without a strike. Leaving, or losing the 90-second lease, forfeits: in two-player games the other player wins, Wild Cards returns the hand to the deck and Ludo removes the tokens. The host moves to the lowest remaining seat and the lobby closes when the last person leaves. Due timers and bot moves are applied on the next view or action, and by the minute cleanup.

Bots move after about 1.2 s (2.5 s while a Catch is possible) and see only what their seat could see.

## Frame bridge

The hub page holds the session and calls the server. After the frame announces `board-games-ready` with the launch id from the URL fragment, the hub checks the exact game origin and frame and passes it a `MessagePort`. The frame accepts the port only from `https://kumori1313.github.io` (or `http://127.0.0.1:5173` and `:4175` locally). The hub sends `view`, `result` and `ended`; the frame sends `action`, `rematch`, `lobby` (host changes game) and `exit`. The frame never receives a token or room code.

## Limits

During a match the hub polls `board_view` once a second (every 4 s while hidden) and keeps the room sync every 2.5 s: about 90 calls a minute per player, within the 600-per-minute budget.

## Run locally

1. Start local Supabase and apply all hub migrations. Set `VITE_ENABLE_BOARD_GAMES=true` for the hub.
2. In the [board-games](https://github.com/Vortezler/board-games) checkout run `npm ci`, `npm run build` and `npm run preview` (`http://127.0.0.1:5182/board-games/`).
3. Build the hub and run `npm run test:board-games`, then `TEST_BOARD_GAMES=true npm run test:e2e -- board-games.spec.js`.

Without Docker, the game repository has a test-only stand-in for local Supabase (`npm run backend:local`) and replays every hub migration in PGlite for the rule, security and differential tests (`HUB_DIR=/path/to/game-hub npm run test:sql`).

## Deployment

The migrations are additive and nothing is visible until the last two steps.

1. Check that `https://vortezler.github.io/board-games/` is live.
2. Apply the `20261215200*` migrations to the hosted project. To stage games one at a time, leave `…200700_enable_board_games` out and set `playable=true` per game in `game_private.board_games`, then on the `board-games` row of `public.game_catalog`.
3. Set the Actions variable `VITE_ENABLE_BOARD_GAMES` to `true` and rerun the Pages workflow.

To roll back, set the variable to `false` and `playable=false` on the catalog row.
