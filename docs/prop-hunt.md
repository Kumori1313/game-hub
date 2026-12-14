# Prop Hunt

Game Hub opens Prop Hunt lobbies at `/game-hub/?game=prop-hunt`. A lobby holds 2–6 players. Create a public or code-only lobby, wait for at least one more guest, and start. Everyone then chooses **Open match**. The game runs in an embedded view served from the game's own site, [Prop Hunt on GitHub Pages](https://vortezler.github.io/prop-hunt/). The game's setup screen lets the host pick the map and round length.

The lobby creator's browser runs the match, so the host should keep the tab open and visible. A guest can reopen the game from the same lobby and rejoin the current match in the same seat. If the host leaves or disconnects, the lobby closes. If a guest leaves or times out, only that seat is freed and the match goes on. New players cannot join once the lobby has started.

## Shared backend

Game Hub verifies its own guest session and owns room discovery, code admission, seat leases, host-only start, and cleanup. `game_private.prop_hunt_room_adapter` handles `start` (two or more connected players), `leave` and `prune`. The shared prune would close a playing room when any member lost its connection, so the adapter frees only that guest's seat and closes the room only when the host's connection expires.

The game talks to the hub page through a browser message port bound to the approved game origin, frame and launch identifier (in the URL fragment). The game receives each member's user id and display name. The hub keeps its Supabase session and room code on its own origin.

Each pair of host and guest has its own private signaling slot in `game_private.prop_hunt_signals`, keyed by lobby, sender and recipient. `public.prop_hunt_signal(lobby, peer, message)` validates the session, live membership, game, room status, role and size (24,000 bytes). A guest may only write to the host and only reads the host's message to itself. The host writes to one guest at a time and reads every guest's message in one call, so a six-player host polls once rather than five times. Removing a membership removes its slots.

The host connects to each guest over WebRTC (a star). If a guest's direct link does not open within 18 seconds, the host moves that guest to two private Supabase Realtime Broadcast lanes: `prop-hunt:<lobby>:<round>:host`, which only the host publishes and every member reads, and `prop-hunt:<lobby>:<round>:peer:<user id>`, which only that guest publishes and only the host and that guest read. The host sends one shared packet five times a second; each relayed guest sends input at most five times a second plus actions.

## Limits

- Request budget: each hub tab makes about 24 room calls a minute plus signaling polls (750 ms while connecting, then 2.5 s), well under the 600-per-minute budget.
- Relay: the Free plan allows 100 Realtime messages per second, shared with the other games; a broadcast counts once plus once per recipient. With five relayed guests the host lane costs 5 × 6 = 30/s and guest input at most 5 × 5 × 2 = 50/s, about 80/s for one full match. Guests send input only when it changes plus a 1 s keepalive, so typical use is far lower; the hub page caps each lane at 7 packets/s. Direct connections cost nothing. Packets stay under 16,000 characters.

## Run locally

1. Start local Supabase and apply all hub migrations. Enable the catalog row: `update public.game_catalog set playable=true where id='prop-hunt';`. Set `VITE_ENABLE_PROP_HUNT=true` for the hub build or Vite server.
2. In the Prop Hunt checkout run `npm ci` and `npm run dev` (serves `http://127.0.0.1:5178/prop-hunt/`).
3. Build the hub and start `node scripts/serve-session-test.mjs`. Open `http://127.0.0.1:4175/game-hub/` in separate browser contexts.
4. Run `npm run test:prop-hunt` against local Supabase for room and signaling tests. Stop the manual hub server and run `TEST_PROP_HUNT=true npm run test:e2e -- tests/browser/prop-hunt.spec.js`. The relay case disables WebRTC for the guests.

## Deployment

Publish the game through its repository's Pages workflow. Apply the hub migration, then set `playable=true` for `prop-hunt` when releasing. Set the Game Hub repository's `VITE_ENABLE_PROP_HUNT` Actions variable to `true` and rebuild the hub.
