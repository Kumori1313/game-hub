# Don't Jinx Larry

Game Hub opens Don't Jinx Larry lobbies at `/game-hub/?game=jinx-larry`. A lobby holds 3 to 6 players. Create a public or code-only lobby, wait until at least three people are connected, and start. Before starting, the host picks the number of rounds (5, 10 or 15), questions per round (3, 4 or 5), difficulty (Ramp, Easy, Medium, Hard, Coin flip or Chaos), seconds per question (10, 20 or 30) and the mode (Standard or Mystery). The match opens automatically for everyone in an embedded view served from the game's own site, [Don't Jinx Larry on GitHub Pages](https://vortezler.github.io/jinx-larry/). There is no rematch: a finished lobby says to create a new one.

Vortezler's client is MIT licensed and ships no third-party code. Its mascot, sounds and question bank are original. [Source and credits](https://github.com/Vortezler/jinx-larry/blob/main/THIRD_PARTY.md)

## How a round plays

Each round one player is secretly chosen as **Larry** (never the same seat twice in a row). Everybody answers the round's one-word questions from a fixed answer list for each question. Larry scores when others say Larry's word; everyone else scores by saying a different word. Questions narrow from Easy through Medium and Hard to a coin flip. In **Standard** mode everyone sees who Larry is. In **Mystery** mode only Larry knows until the round ends. When everybody has locked in, or time runs out, the answers are revealed in groups with points.

| Tier | Larry, per player who matched | Normal player who avoided Larry |
| --- | --- | --- |
| Easy | 9 | 2 |
| Medium | 4 | 2 |
| Hard | 3 | 4 |
| Coin flip | 1 | 4 |

Bonuses: Sweep +3 for Larry (two or more normal players answered and all matched), Pack +1 for a normal player who avoided Larry but shared a word with another normal player, and +1 in Mystery mode for every normal player who avoids Larry. The values are rows of `game_private.jinx_scoring` and `jinx_rules`, generated from the game's `src/shared/constants.ts`.

## Server-owned rules

No browser runs the match. The rules live in migration `20261215150000_jinx_larry_rooms.sql`:

| Table (`game_private`) | Holds |
| --- | --- |
| `jinx_questions`, `jinx_answers` | The question bank (163 questions) and each question's valid words and spellings |
| `jinx_scoring`, `jinx_rules` | Per-tier points, bonuses, phase lengths and the minimum player count |
| `jinx_settings` | Host-chosen settings for a waiting lobby |
| `jinx_matches` | Public state: phase, round, question, deadline, revision, Larry, restarts, used questions, round queue |
| `jinx_players` | One row per seat: user, score, pending round points, awards counters, active flag |
| `jinx_submissions` | Locked answers (private until reveal) |
| `jinx_results` | The reveal of each question, kept for the round-end and final screens |

All have row level security enabled and no browser grant. `public.jinx_view(p_lobby)` returns only the caller's view: phase, deadline, the question and its valid words during the question and reveal, who has locked in (yes or no), the caller's own answer, and, at the reveal, the answers grouped by word. `public.jinx_action(p_lobby, p_revision, p_action, p_payload)` accepts `configure` (host, waiting lobby) and `submit`. Every call validates the Auth session, live membership, game, phase and revision and holds the lobby row lock. A stale revision or an out-of-phase submit returns the fresh view with `stale: true`; it is never replayed. A second submission for the same question is refused. Larry and the questions are chosen with `extensions.gen_random_bytes`.

**Hidden data.** Before the reveal no response contains another player's answer. In Mystery mode a non-Larry player's view never contains Larry's seat, other players' scores or deltas, or anything that tells Larry's group apart, until the round-end reveal. The room snapshot carries only the settings and the phase and round counters.

**Timers.** Deadlines are timestamps checked on every `jinx_view`, `jinx_action` and by the minute cleanup through the adapter's `prune`; each tick advances at most one phase. `rev` changes on phase transitions only, so six simultaneous submissions are not stale.

**Departures.** `game_private.jinx_larry_room_adapter` handles `start` (three connected members, `playable` flag), `leave`, `prune` and `snapshot`. If Larry leaves during the intro, a question or the reveal, the round is cancelled (same round number, a new Larry, no points). If fewer than three active players remain, the match finishes and the departed players stay on the board. If the host leaves, the lowest remaining seat becomes host.

The migration runs after `20261215044812_enable_last_shell` and replaces `dispatch_room_game` with the Last Shell version plus a `jinx-larry` branch; every other branch is unchanged. It inserts the catalog row (`3`–`6` players, contract version 2, launch path `/jinx-larry/`) with `playable=false`. Turning the row on is a separate step for the maintainer (see Deployment).

## Frame bridge

The hub page holds the session and calls the server. It forwards each new view to the frame over a `MessagePort` created after the frame announces `jinx-larry-ready` with the launch id from the URL fragment, and only for the exact game origin (`https://vortezler.github.io` or `http://127.0.0.1:5181` locally) and frame. The frame accepts the port only from the published hub origin (`https://kumori1313.github.io`, plus `http://127.0.0.1:5173` and `:4175` locally). The frame sends `submit` and `exit` requests; the hub validates their shape (string id up to 64 characters, string answer up to 200 characters, integer or null revision) before calling the RPCs and replies with `result`. The hub sends `view` and `ended`. The frame never receives a token, a room code or another player's data. The frame is sandboxed with `allow-scripts allow-same-origin`: it has no `allow-forms`, so the game does not use HTML form submission.

## Limits

The hub polls `jinx_view` once a second during a match (every 4 s while the tab is hidden) and keeps the usual room sync every 2.5 s: about 85 calls a minute per player, well under the 600-per-minute budget even with six players.

## Run locally

1. Start local Supabase and apply all hub migrations. Enable the catalog row: `update public.game_catalog set playable=true where id='jinx-larry';`. Set `VITE_ENABLE_JINX_LARRY=true` for the hub build or Vite server.
2. In the Don't Jinx Larry checkout run `npm ci`, `npm run build` and `npm run preview` to serve the production build at `http://127.0.0.1:5181/jinx-larry/`.
3. Build the hub and start `node scripts/serve-session-test.mjs`. Open `http://127.0.0.1:4175/game-hub/` in separate browser contexts.
4. Run `npm run test:jinx-larry` against local Supabase. Stop the manual hub server and run `TEST_JINX_LARRY=true npm run test:e2e -- tests/browser/jinx-larry.spec.js`.

Without Docker, the game repository can stand in for local Supabase: `npm run backend:local` replays every hub migration in PGlite and serves the few endpoints the hub uses on `http://127.0.0.1:54321`. It is a test aid only (unsigned tokens). The same repository also replays every migration in-process and runs the full rule scenarios without any server: `HUB_DIR=/path/to/game-hub npm run test:sql`.

## Deployment

Verify the game's Pages build, apply `20261215150000_jinx_larry_rooms.sql`, and set the Hub repository's `VITE_ENABLE_JINX_LARRY` Actions variable to `true`. Publish the Hub update, then enable the catalog row with a follow-up migration, as Last Shell did:

```sql
update public.game_catalog set playable = true where id = 'jinx-larry';
```

See the [release runbook](release-runbook.md). Later question-bank additions are new migrations; applied migrations are never edited.
