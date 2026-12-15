# Prop Hunt and Sniper Duels

| Game | Hub lobby | Game route and source | Human players | License |
| --- | --- | --- | --- | --- |
| Prop Hunt | `/game-hub/?game=prop-hunt` | [/prop-hunt/](https://vortezler.github.io/prop-hunt/) · [Vortezler/prop-hunt](https://github.com/Vortezler/prop-hunt) | 2–6 | MIT code, CC0 Kenney art and original sprites. [Credits](https://github.com/Vortezler/prop-hunt/blob/main/THIRD_PARTY.md) |
| Sniper Duels | `/game-hub/?game=sniper-duels` | [/sniper-duels/](https://vortezler.github.io/sniper-duels/) · [Vortezler/sniper-duels](https://github.com/Vortezler/sniper-duels) | 2–4 | MIT code, MIT three.js and Counter-Attack Web components, Apache-2.0 Rapier, CC0 rifle model. [Credits](https://github.com/Vortezler/sniper-duels/blob/main/THIRD_PARTY.md) |

In Game Hub, enter a guest name and create or join a public or code-only lobby. With at least two connected players, the creator chooses **Start match**. Each player chooses **Open match**. The creator runs the simulation in their browser and should keep the game tab open. Players can reload their own game while their lobby seat is active. The host leaving ends either lobby. A guest leaving frees their seat. Sniper Duels also closes when fewer than two people remain. Both standalone game sites offer solo play with bots. In Sniper Duels, press Escape to exit fullscreen before using the hub’s match controls.

## How the integration works

The games run in cross-origin iframes. Each game receives a message port after a handshake bound to the frame, game origin, and launch ID. The hub sends display names and room-scoped member keys. It keeps the guest session, lobby code, and Supabase connections in the hub page.

Both games use the shared Supabase rooms API. They exchange WebRTC setup through a per-recipient signaling RPC that checks active membership and player roles. If direct connectivity fails, the Realtime fallback uses a shared host broadcast lane and a separate private input lane for each guest. Private channel authorization is evaluated when a client joins. The hub closes its channels on exit and the host bridge removes a guest's lane when the roster changes. [Supabase Realtime authorization](https://supabase.com/docs/guides/realtime/authorization)

## Local verification

Start local Supabase and apply the migrations. Enable these catalog rows in your local development database.

```sh
npx supabase migration up
npx supabase db query "update public.game_catalog set playable = true where id in ('prop-hunt', 'sniper-duels');"
```

Build and preview each game from its own checkout in separate terminals.

```sh
# In prop-hunt
npm ci
npm run build
npm run preview -- --port 5178
```

```sh
# In sniper-duels
npm ci
npm run build
npm run preview -- --port 5179
```

With `.env.local` pointing at local Supabase, build the hub and run the API and browser checks.

```sh
VITE_ENABLE_PROP_HUNT=true VITE_ENABLE_SNIPER_DUELS=true npm run build
npm run test:embedded-games
TEST_EMBEDDED_GAMES=true npm run test:e2e -- tests/browser/embedded-games.spec.js
```

For a manual session, run `node scripts/serve-session-test.mjs` with port 4175 free. Open `http://127.0.0.1:4175/game-hub/` in separate browser profiles or private windows to use different guest identities. Restore `playable = false` on the local rows when done if you want to test the initial rollout state.

## Production rollout

Verify each owner's Pages build serves the compatible Game Hub bridge. Apply the hub migration to the hosted Supabase project and enable each catalog row via a follow-up migration. Set `VITE_ENABLE_PROP_HUNT` and `VITE_ENABLE_SNIPER_DUELS` to `true` as GitHub Actions variables for Game Hub, then rebuild and smoke-test the published hub. The two switches let you roll out either game independently.
