# Sling Fight

Sling Fight publishes from its own repository to `/sling-fight/` on the trusted Pages origin. The Game Hub card opens the game's public lobby list and private code flow. It shares the hub's anonymous identity through `game-hub-auth`. Training, roaming, and solo matches against one to six bots run entirely in the game client.

## Room and transport contract

- Game ID `sling-fight`, room contract 2, and 2–7 human seats. The migration widens the shared capacity and seat constraints only for Sling Fight. Existing games retain their catalog limits.
- The hub's existing `room_action` manages admission and leases. The room creator can start when at least two players are in the lobby. An admitted guest can reconnect while their lease lives. Host departure interrupts the round. Results are casual and supplied by the host.
- The guarded `sling_exchange` RPC exchanges limited, room- and round-bound WebRTC signals and submits the host's terminal scoreboard. A guest's input lane is bound to their verified seat. Private Supabase Broadcast carries fallback traffic. A relay epoch rotates after membership removal because Realtime can cache subscription authorization.
- One Sling Fight room at a time can hold a short relay lease. At full fallback occupancy, six host broadcasts and up to three input broadcasts per guest each second use about 78 Realtime events per second before platform overhead and traffic from other games. Check both Realtime throughput and monthly usage during the pilot. The same Supabase project supports every game.

## Test with local Supabase

1. In this repository, apply the room migration with the Supabase CLI on the local stack. Keep the production catalog flag false until rollout.
2. Enable the game temporarily in the local database with `update public.game_catalog set playable=true where id='sling-fight';`. Use the same local URL and publishable key in both checkouts. Set `VITE_ENABLE_SLING_FIGHT=true` for the hub.
3. Build both sites. Start `node scripts/serve-session-test.mjs` in the hub, setting `SLING_FIGHT_SITE_DIR` if the game checkout is somewhere other than `../sling-fight`. The site opens from `http://127.0.0.1:4175/game-hub/`.
4. In Sling Fight, run `SLING_ONLINE_TESTS=true E2E_BASE_URL=http://127.0.0.1:4175 npm run test:e2e`. The Chromium test uses eight anonymous identities, checks the seven-seat limit, and plays direct, mixed, and fully relayed rounds against the local backend. It checks direct state packets with 50 ms one-way delay and 2% simulated packet loss. Run `node scripts/check-backend.mjs` with the local Supabase environment in the hub to check Data API exposure.
5. Restore the local flag with `update public.game_catalog set playable=false where id='sling-fight';` when testing is complete.

## Rollout

Publish the game client first. Apply the room migration with the catalog entry disabled, then apply the separate enable migration before publishing the Hub with `VITE_ENABLE_SLING_FIGHT=true`. Open the Hub card and verify that two guests can join a private lobby and start a match. Monitor shared Supabase usage during playtests. To suspend circulation, turn off the Hub listing and disable the game in a versioned catalog migration.
