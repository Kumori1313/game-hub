# Game Hub

The discovery hub for small multiplayer games. Tic-tac-toe lives in a separate [repository](https://github.com/Kumori1313/tic-tac-toe). Guest entry is implemented: enter or change a display name, restore your anonymous session, and navigate between the hub and tic-tac-toe. Public lobbies and waiting rooms are implemented in the game site. Two guests can play complete tic-tac-toe matches with synchronized turns and results.

## Develop a compatible game

Start with the [game development guide](docs/game-development-guide.md). It covers independent game repositories, routes and asset paths, shared guest identity, lobby/backend integration, local testing, and deployment. Your game can use its own visual design; matching the hub’s UI is optional.

## Local development

Requires Node.js 22.12+ and npm. Use Node 22 for parity with CI.

```bash
npm ci
cp .env.example .env.local
npm run dev
```

Open `http://127.0.0.1:5173/game-hub/`. Start both repositories to follow their local links. Production links target the matching GitHub Pages project paths.

## Backend setup

The hub owns the single shared `supabase/` configuration and future SQL migrations. Do not create a second backend for the game. See [Phase 2 setup](docs/phase-2-setup.md) for Docker, local credentials, hosted setup, and troubleshooting.

Configure `.env.local` with `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY`. These values are bundled into browser code; never supply a secret/service-role key. Both apps use the `game-hub-auth` session storage key. Local dev ports have separate browser storage; shared-origin session handoff must be verified with both production paths.

## Commands and validation

- `npm run dev`: start the local Vite server.
- `npm run build`: produce `dist/` with the `/game-hub/` base path.
- `npm run preview`: serve the production build locally.
- `npm test`: run guest validation and session-service checks with Node’s built-in test runner.
- `npm run check:backend`: verify local anonymous sign-in, identity, and restricted lobby Data API. Creates one local guest, then signs out; no hosted requests are allowed.

Guest behavior is tested with Node’s built-in runner; no coverage threshold is configured. Local API integration tests cover lobby/move authorization, all winning lines, draws, duplicate submissions, and concurrent writes. Never treat a successful build as gameplay validation.

## Deployment

GitHub Actions builds pull requests and deploys `main` to GitHub Pages. Select **GitHub Actions** as the Pages source. Add repository Actions variables `VITE_SUPABASE_URL` and `VITE_SUPABASE_PUBLISHABLE_KEY` for the hosted project, using identical values in both repositories. Without them the landing page still builds, with no backend client. Re-run deployment after changing variables.

Published URL: https://kumori1313.github.io/game-hub/

## Conventions

Use ES modules, two-space indentation, single quotes in JavaScript, and kebab-case file names. Keep source in `src/` and verification scripts in `scripts/`. Dependencies are pinned and lockfiles committed. No formatter or linter is configured.

## Guest identity contract

Both sites use the same Supabase project and `game-hub-auth` browser storage key. Display names are trimmed, limited to 24 Unicode code points, and saved in Auth `user_metadata.display_name` alongside the guest UUID. Names are untrusted labels, never authorization claims. User-visible names are rendered with `textContent`.

Production navigation uses the two project paths on the same origin, so the session survives navigation. Different local dev ports do not share browser storage. Clearing site data or switching devices loses the guest identity; a missing session prompts for entry again. Network failures preserve saved sessions and entered names.

## Browser verification

Install Chromium once with `npx playwright install chromium`. Start local Supabase, configure the same local backend in both repositories, and build each site. Then run:

```bash
GAME_SITE_DIR=/absolute/path/to/tic-tac-toe npm run test:e2e
```

The test server hosts both builds under one origin to exercise production-style session handoff. The suite covers name validation, safe text rendering, identity continuity, duplicate display names, connection failures, offline recovery, missing sessions, keyboard input, and a 320px viewport. Screenshots are written to `/tmp/game-hub-phase3.png` and `/tmp/tic-tac-toe-phase3.png`.

To verify deployed sites, use `E2E_BASE_URL=https://kumori1313.github.io npm run test:e2e`. Browser tests create anonymous test users in the target backend; use local Supabase for routine work. Both builds must use the local project URL for local verification.

## Visual design and themes

The shared visual language uses original SVG artwork (`public/art/playfield.svg`), a plum mission banner, editorial typography, and a grid of game cards. Semantic color tokens in `src/style.css` support both themes. Dark is the first-visit default, even when the operating system prefers light. The navigation toggle saves `dark` or `light` under the origin-wide `game-hub-theme` key, which is independent of guest identity.

A small inline head script selects the saved theme before paint. If storage is unavailable, dark remains the default and the toggle still works for the current page. `src/theme.js` also synchronizes other tabs. The hub has no game preview. Each game's own lobby screen shows its decorative preview (tic-tac-toe's scroll-driven board, poker's static table) and hides it once a match starts.

The hub’s [component guide](https://github.com/Kumori1313/game-hub/blob/main/docs/ui-components.md) documents matching styles, future screen sketches, and verification. For the existing matching sites, keep copied presentation files aligned until they are extracted into a package. New games may use their own UI; follow the [game development guide](docs/game-development-guide.md) for platform compatibility.

## Public lobbies

The tic-tac-toe site supports public discovery, creating/joining/leaving two-player rooms, host-only start, refresh recovery, connection feedback, and interruption. Started matches show a synchronized board with server-validated turns and results. See the [lobby contract](https://github.com/Kumori1313/game-hub/blob/main/docs/lobby-contract.md) for API permissions, the 90-second lease, scheduled cleanup, and the seven-day retention policy.

Apply local migrations with `npx supabase migration up` before backend/browser tests. `npm run test:lobbies` exercises real local APIs and uses the local Docker database to force lease expiry and test cleanup. It never targets a hosted project. Migrations and scheduled maintenance are versioned in `supabase/migrations/`.

## Backend security

See the [Phase 5 review](docs/security-review.md) for authorization boundaries, move validation, request limits, deployment, monitoring, and remaining release decisions. Run `npm run test:security` against local Supabase to verify them. The [Phase 6 gameplay contract](docs/gameplay-contract.md) covers the playable board, synchronization, and recovery.

## Release verification

Use `GAME_SITE_DIR=/absolute/path/to/tic-tac-toe POKER_SITE_DIR=/absolute/path/to/poker npm run test:release` with local Supabase to check both repositories and the full flow. Set `E2E_BROWSER=firefox` for a second browser engine. See the [release runbook](docs/release-runbook.md), [verification report](docs/release-report.md), and [small-group playtest guide](docs/playtest-guide.md).

## Shared rooms (milestone 8.1)

Rooms can be public or code-only. Tic-tac-toe retains two seats; poker supports host-selected capacity from two to six. Completed tic-tac-toe games offer a rematch when both connected players agree. The initial X player is random, and rematches swap marks independently of hosting.

The hub’s [shared room contract](https://github.com/Kumori1313/game-hub/blob/main/docs/shared-room-contract.md) documents the versioned API, previous-client compatibility, private codes, and round safety. Release checks accept `GAME_SITE_DIR`, `POKER_SITE_DIR`, and `RELAY_SITE_DIR` for the sibling checkouts.

## Poker (milestone 8.2)

Play-money No-Limit Hold’em supports 2–6 players, private hole cards, server-authoritative bets and payouts, and successive hands in the same room. Defaults are 1,000 chips each, 10/20 blinds, and a 30-second turn clock. Hosts can configure chips, blinds, turn time, seat limit, and bounded rebuys before creating a lobby. Rules lock for that room. See the [Hold’em contract](docs/poker-contract.md). Run `npm run test:poker` against local Supabase for rule, privacy, and chip-accounting fixtures.

Hosts can add or remove bots before starting a poker table. Bots and humans share the same seat limit, so solo play and mixed tables both work. Bots use a basic server-side strategy and are labeled in the lobby and game. Run `npm run test:bots` for local integration coverage; see [bot rules and behavior](docs/poker-contract.md#bots-and-mixed-tables).

Run `npm run test:settings` locally for configurable poker and rebuy coverage. All players see the agreed settings before play; valid hosting preferences are saved in the browser.

## Relay Room

Two guests can play the co-op flashlight prototype through the shared lobby system. See [Relay Room setup and playtest](docs/relay-room.md) for the local migration, same-origin launch commands, and release settings.

## Counter-Attack Web

Open **Counter-Attack Web lobbies** to host or join a two-player match on the game owner’s site. See [Counter-Attack Web integration](docs/cs-web.md) for connection behavior and local tests.

## Prop Hunt and Sniper Duels

Prop Hunt supports 2–6 people and Sniper Duels supports 2–4. Both use Game Hub lobbies and run on the game owner’s site. See [Prop Hunt and Sniper Duels integration](docs/embedded-games.md) for local setup, tests, and rollout.

## Last Shell

Open **Last Shell lobbies** to host or join a two-player shotgun duel on the game owner’s site. The rules and the secret shell order run on the hub’s backend; each player’s frame receives only their own view. **Practice vs bot** opens a local match without a lobby. See [Last Shell integration](docs/last-shell.md) for the server rules, bridge and local tests.

## Don't Jinx Larry

Open **Don't Jinx Larry lobbies** to host or join a word-matching party game for three to six players on the game owner’s site. One player is secretly Larry each round and wants everyone to say his word; everyone else wants to say something different. The rules, question bank and every answer stay on the hub’s backend; each player’s frame receives only their own view. See [Don't Jinx Larry integration](docs/jinx-larry.md) for the server rules, bridge, local tests and rollout.

## Board Game Night

Open **Board Game Night lobbies** for Drop Four, Checkers, Chess, Fleet Command, Wild Cards and Ludo, with friends or bots, on the game owner’s site. The rules, hidden hands and fleets run on the hub’s backend; each player’s frame receives only their own view. See [Board Game Night integration](docs/board-games.md) for the server rules, bridge, tests and deployment.
