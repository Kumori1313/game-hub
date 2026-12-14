# Sniper Duels

Game Hub opens a two-seat Sniper Duels lobby at `/game-hub/?game=sniper-duels`. Create a public or code-only lobby, wait for another guest, and start the match. Both players then choose **Open match**. The game runs in an embedded view served from the game owner's site, and the lobby stays active in the same tab. [Sniper Duels source](https://github.com/Vortezler/sniper-duels)

Sniper Duels is a first-person, one-against-one sniper duel. The lobby creator picks the map (Skyscrapers, Jungle, Desert Town or a different one each round) and the winning score (3, 5 or 10) inside the game, and their browser runs the match at 64 ticks a second. Keep the host tab open. The guest can reload or reopen the game from the same active lobby and rejoin the running match. Relaunching the host game starts a fresh match. Either player leaving ends the room.

## Shared backend

This follows the Counter-Attack Web integration ([cs-web.md](cs-web.md)) with its own names:

- Catalog row `sniper-duels`, 2–2 players, contract version 2, launch path `/sniper-duels/`. It ships with `playable=false`.
- `game_private.sniper_duels_room_adapter` (host-only start with two connected players; any leave during play closes the room) and a `sniper-duels` branch in `dispatch_room_game`.
- `public.sniper_duels_signal` stores each player's latest WebRTC offer, answer or relay message in `game_private.sniper_duels_signals`, after checking the caller's session, live seat, game, room status and role (host: `offer`, `relay`; guest: `ready`, `answer`, `relay-ready`).
- Relay fallback on private Realtime Broadcast topics `sniper-duels:<lobby>:<round>:host` and `:peer`. Members may read both lanes; each may publish only its own. The hub relay (`src/sniper-duels-relay.js`) forwards only host snapshots (`t: 'snap'`) and guest commands (`t: 'cmd'`), limits each side to a 3-message burst and about 14 messages a second, and drops envelopes over 16,000 characters.
- The iframe handshake uses `sniper-duels-ready` and `sniper-duels-connect` messages bound to the approved game origin, frame and launch identifier. The game accepts only `https://kumori1313.github.io`, or `http://127.0.0.1:5173` and `:4175` when it is itself served from `127.0.0.1`.

On a direct connection the host sends 21 snapshots a second and the guest 64 commands a second; on the relay both drop to about 13 a second, about 26 counted Realtime messages a second for one match.

## Run locally

1. Start local Supabase and apply all hub migrations. Enable the game for local play with `update public.game_catalog set playable=true where id='sniper-duels';`. Set `VITE_ENABLE_SNIPER_DUELS=true` for the hub build or Vite server.
2. In the Sniper Duels checkout run `npm ci` and `npm run build`, then `npm run preview -- --port 5179 --strictPort` (or `npm run dev`, which also uses port 5179).
3. Build the hub and start `node scripts/serve-session-test.mjs`. Open `http://127.0.0.1:4175/game-hub/` in two browser contexts.
4. Run `npm run test:sniper-duels` against local Supabase for room, signaling and relay-policy tests (it enables the game for its run and disables it again). Then run `TEST_SNIPER_DUELS=true npm run test:e2e -- tests/browser/sniper-duels.spec.js` with the game enabled. The direct case uses WebRTC; the relay case disables it. Both reload the guest frame mid-match.

## Deployment

Publish the game through its repository's Pages workflow (`https://vortezler.github.io/sniper-duels/`). Apply the hub migration, then enable the game with a migration that sets `playable=true`, and set the Game Hub repository's `VITE_ENABLE_SNIPER_DUELS` Actions variable to `true`. Rebuild the hub.

## Merging with other games

`dispatch_room_game` is redefined in full by each game's migration. This branch starts from the newest version on `main` (`20261121160136_cs_web_rooms.sql`) and keeps every branch. If another game that also redefines it (such as Prop Hunt) merges first, add that game's branch to the Sniper Duels migration before merging, and likewise for `frames` in `vite.config.js`, `src/game-catalog.js` and `src/main.js`.
