# Last Shell

Game Hub opens Last Shell lobbies at `/game-hub/?game=last-shell`. A lobby holds exactly two players. Create a public or code-only lobby, wait for the second guest, and start. Before starting, the host picks the arena (Flooded Bunker, Abandoned Casino, Storm Cargo Ship, Frontier Saloon or Random) and the match length (1 round, best of 3 or best of 5). The match opens automatically for both players in an embedded view served from the game's own site, [Last Shell on GitHub Pages](https://vortezler.github.io/last-shell/). **Practice vs bot** opens a local match against a bot without a lobby; it never touches the backend.

Vortezler's Last Shell client and Three.js are MIT licensed. Its shotgun model is CC0. [Source and asset credits](https://github.com/Vortezler/last-shell/blob/main/THIRD_PARTY.md)

Each round starts both players at 4 health. Each load holds 2–8 shells with at least one live and one blank; both players see the counts, never the order. On a turn a player uses any number of items, then shoots themselves or the opponent. A live shell removes 1 health (2 when overcharged). A blank aimed at yourself keeps your turn. Turns have a 45-second clock; on timeout the server shoots the opponent. The loser of a round starts the next; the first starter is random. After a match both players can agree to a rematch in the same lobby.

## Server-owned rules

Unlike the other embedded games, no browser runs the match. The rules live in migration `20261215030000_last_shell_rooms.sql`:

| Table (`game_private`) | Holds |
| --- | --- |
| `shell_settings` | Host-chosen arena and length for a waiting lobby |
| `shell_matches` | Public state: revision, round, wins, health, turn, deadline, overcharge, tripwire flags, winner |
| `shell_secrets` | Remaining shell order and the one private X-Ray result |
| `shell_items` | Items per seat (at most six) |
| `shell_events` | Numbered public log the client animates |

None has a browser grant. `public.shell_view(p_lobby, p_since)` returns only the caller's view: health, items, public counts (`null` after a Polarity Switch for the rest of that load), turn, deadline, events after `p_since`, revision and the caller's own X-Ray result. It never contains the shell order. `public.shell_action(p_lobby, p_match, p_revision, p_action, p_item, p_target, p_since)` accepts `configure` (host, waiting lobby), `use_item` and `shoot`. Every call validates the Auth session, membership, game, live connection lease (gameplay), turn, match id, revision and item ownership, and holds the lobby row lock. A stale match id or revision returns the fresh view with `stale: true`; it is never replayed. Shuffles use `extensions.gen_random_bytes` with rejection sampling.

Expired turns are enforced on the next read or action and by the minute cleanup through the adapter's `prune`. `game_private.last_shell_room_adapter` handles `start` (two connected players, `playable` flag), `leave` (a running match is forfeited), `prune` (a player whose 90-second lease expires forfeits; if both expire the lobby closes), `rematch`/`cancel_rematch` (both players must consent; the next match gets a new id) and `snapshot` (settings and a result summary, no secrets).

The migration runs after `20261215013538_embedded_multiplayer_games` and replaces `dispatch_room_game` with that version plus a `last-shell` branch; every other branch is unchanged.

## Frame bridge

The hub page holds the session and calls the server. It forwards each new view to the frame over a `MessagePort` created after the frame announces `last-shell-ready` with the launch id from the URL fragment, and only for the exact game origin (`https://vortezler.github.io` or `http://127.0.0.1:5180` locally) and frame. The frame accepts the port only from the published hub origin (plus `http://127.0.0.1:5173` and `:4175` locally). The frame sends `action`, `rematch` and `exit` requests; the hub validates their shape before calling the RPCs. The frame never receives a token or room code.

## Limits

The hub polls `shell_view` once a second during a match (every 4 s while the tab is hidden) and keeps the usual room sync every 2.5 s: about 85 calls a minute per player, well under the 600-per-minute budget. The event log keeps the latest 200 events per lobby.

## Run locally

1. Start local Supabase and apply all hub migrations. Enable the catalog row: `update public.game_catalog set playable=true where id='last-shell';`. Set `VITE_ENABLE_LAST_SHELL=true` for the hub build or Vite server.
2. In the Last Shell checkout run `npm ci`, `npm run build`, and `npm run preview` to serve the production build at `http://127.0.0.1:5180/last-shell/`. Use `npm run dev` for development.
3. Build the hub and start `node scripts/serve-session-test.mjs`. Open `http://127.0.0.1:4175/game-hub/` in two browser contexts.
4. Run `npm run test:last-shell` against local Supabase. Stop the manual hub server and run `TEST_LAST_SHELL=true npm run test:e2e -- tests/browser/last-shell.spec.js`.

The game repository also replays every hub migration in an in-process Postgres (PGlite) and runs the full rule scenarios, security and randomness checks against this SQL without Docker: `HUB_DIR=/path/to/game-hub npm run test:sql`.

## Deployment

Verify the game's Pages build, apply `20261215030000_last_shell_rooms.sql`, and set the Hub repository's `VITE_ENABLE_LAST_SHELL` Actions variable to `true`. Publish the Hub update, then enable the catalog row with `20261215044812_enable_last_shell.sql`. See the [release runbook](release-runbook.md).
