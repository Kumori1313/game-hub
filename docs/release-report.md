# Phase 7 release report

Status: automated release verification and owner-reported laptop/mobile play passed; external feedback is recorded below. Separate-person playtest details remain unconfirmed.

## Candidate and user feedback

- Hub application baseline: `1542d375066c5c23c9adc5a543612d7f2d36cb6c`.
- Game: `34729da906ea4546b99981756803e7c995bb5c6d`.
- The owner reports successful self-play across two different browsers and confirms full lobbies reject another join. The owner subsequently confirmed successful play across a laptop and a mobile device and supplied external feedback. Browser/OS/network details and whether different people played together were not specified.

## Verification record

The Chromium local suite passes all 17 scenarios, including a host plus two contenders released together for the last seat. Exactly one contender joins; the loser remains outside with a full-room message and cannot create a third seat. Backend API/concurrency/rules/expiry/retention suites pass locally. The new `test:release` command completes successfully with Firefox.

Production review confirms the organization is on Free, the scheduled cleanup job is enabled and its latest run succeeded, there are no terminal rooms beyond the retention window, and every application table has RLS. Database size was approximately 13 MB at review. There are zero outstanding declared production configuration changes. Existing advisor notices remain documented in the security review; no permissive test policy or paid resource was added.

Runtime dependency audit reports zero known vulnerabilities. The full audit still reports the development-only picomatch advisory and its dependency chain (four high-severity entries). The upstream advisory lists no patched version. This is not a clean full audit; development/build inputs remain trusted and the dev server stays on loopback. See the [security review](security-review.md).

## Browser and build evidence

| Check | Result |
| --- | --- |
| Local Chromium | All 17 scenarios pass. |
| Local Firefox | All 17 scenarios pass using Playwright’s bundled Firefox 159 fallback build on Fedora. |
| Published Chromium smoke | All four release/gameplay scenarios pass, including the competing joins and complete X/O wins/draws. |
| Builds and unit checks | Pass in both repositories. |
| Backend integration | Lobby and security/game-rule suites pass; expiry is simulated only locally. |
| Viewports/themes | 320px phone, 768px tablet, and 1440px desktop layouts; dark/light tokens, focus/validation, reduced motion, and keyboard moves checked automatically. |
| User report | Successful play in two browsers and across laptop/mobile devices; full-room entry is rejected. |

Playwright is pinned at 1.65.1. These browser checks exercise independent sessions; they are not a physical-device, screen-reader, load, or formal accessibility certification. The published suite is intentionally smaller to respect hosted signup limits; the Phase 6 full published suite already passed before these release additions. No gameplay code changed in Phase 7.

## Pending human checks and decisions

- [x] Successful play on separate devices, including laptop and mobile, reported by the owner.
- [x] External feedback recorded and prioritized for Phase 8.
- [ ] Confirm a complete session between separate people and record browser/OS/network details.
- [ ] Safari/device-specific and assistive-technology behavior; viewport automation does not establish these.
- [ ] Before wider public promotion, revisit CAPTCHA setup and the upstream development-tool fix.

No external invitations have been sent and no custom usage alerts have been created. Provider quota notifications and Dashboard review are documented; monitor usage during the invited pilot. Use the [playtest guide](playtest-guide.md) and [release runbook](release-runbook.md).

## Pilot feedback and Phase 8 follow-up

No gameplay failure was reported in the laptop/mobile test. External feedback identified three usability requests:

| Feedback | Current behavior | Proposed follow-up |
| --- | --- | --- |
| Host always moves first | Host is X; X starts, as specified for the first release. | Decouple hosting from marks. Randomly assign X for the initial game and swap X/O on rematches. |
| Playing again requires rebuilding the room | One match per lobby; both players leave and join a new room. | Offer a rematch after a completed game, keep both players in the room, and require both to accept. |
| No code-only rooms | All waiting rooms appear in public discovery. | Add a private/code-only option while retaining public lobbies. Exclude private rooms from public discovery and validate the code on the backend. |

These requests were implemented in milestone 8.1, as recorded below. Poker gameplay remains a later milestone. Host permissions should remain separate from move order; private-room access must not depend only on hiding a link in the interface.

## Milestone 8.1 completion

- Hub client/migration: `88a0f48`; tic-tac-toe: `142d753`; poker lobby preview: `1743e69`.
- All 19 browser scenarios pass locally in Chromium and Firefox, including private admission, retained rematch rooms, swapped marks, stale-round replies, and six-seat rooms.
- Four focused published scenarios pass across all three sites, covering complete tic-tac-toe games/recovery, private entry/rematches, and the poker preview with a seventh guest kept outside a full room.
- Unit checks and builds pass in all three repositories. Existing lobby/security/rule suites, new shared-room integration checks, API surface checks, and isolated legacy-data migration replay pass.
- Firefox testing exposed a discovery-refresh interaction that could replace a Join control between pointer-down/up. Both clients now preserve controls during updates, and the explicit mid-click-refresh regression passes in both engines and live.
- Migration `20261118030904` is applied. Hosted checks confirm no missing seats, RLS on every application table, private vote/helper access denied, and poker capacity six with gameplay disabled. Advisor notices remain the documented intentional guest-access/private-table/password notices; production has zero outstanding declared configuration changes.
- All three Pages deployments succeeded. No paid resource, project, or plan upgrade was added. The open development-tool advisory and wider-release CAPTCHA decision remain documented.

Poker is a lobby preview at https://kumori1313.github.io/poker/. Dealing, private cards, betting, payouts, and successive hands begin in milestone 8.2; chip/blind/table controls follow in 8.3. The poker repository initially contained its MIT license, which was retained.

## Milestone 8.2 completion

Play-money No-Limit Texas Hold’em is live at https://kumori1313.github.io/poker/. Fixed defaults are 1,000 chips per player, 10/20 blinds, and a 30-second turn clock. Configurable tables remain milestone 8.3. See the [Hold’em contract](poker-contract.md).

- Implementation commits: hub `267787f`, poker `364d0b0`, tic-tac-toe shared client `908fc26`; staged activation and upgrade checks `e1bce61`.
- All 21 browser scenarios pass locally in Chromium (1.6 minutes) and Firefox (1.8 minutes). New scenarios complete a showdown, refresh private cards, deal a successive hand, fold without exposing future cards, and continue a three-player table after host departure. Narrow-screen light mode and keyboard controls pass.
- Three focused published Chromium scenarios pass (1.1 minutes): complete tic-tac-toe games/recovery, successive heads-up Hold’em hands, and three-player betting/recovery/host transfer. These checks used independent anonymous browser sessions; they do not establish physical-device or Safari behavior.
- Eight unit checks and production builds pass in each repository. Lobby/security/shared-room suites, the local API surface check, poker rule/accounting fixtures, and isolated legacy-data upgrade replay pass. The replay preserves active tic-tac-toe gameplay and verifies disabled-before/enabled-after poker activation.
- Poker fixtures cover every hand category and kickers, wheel straights, unequal all-ins and side pots, split/odd chips, unmatched returns, heads-up button/blind rotation, short and cumulative all-ins, six-way all-ins with unique cards, chip conservation, concurrent/stale requests, unauthorized/private-card access, idempotent host-only starts, trusted timeouts, leases, and departed all-in eligibility.
- Hosted migrations `20261118222942` and `20261118223537` are applied and history matches local files. The engine deployed with the catalog disabled; activation followed successful deployment of all three compatible clients. Hosted checks confirm three new RLS tables, no guest card-table/helper access, and no unauthenticated action grant.
- Hosted advisors report the existing intentional guest-access/password notices and private tables without policies; the latter deny direct browser access. Performance findings are informational unused indexes. The local image reports its unused Vault extension version notice. No new declared production configuration differences exist. The previously documented development-tool advisory remains open.
- GitHub Pages deployments succeeded. Existing Supabase Free resources were retained; no paid project, branch, plan, or service was added.

## Poker bots follow-up

Hosts can add/remove labeled bots before starting. Humans and bots share the selected 2–6-seat capacity, supporting one human with up to five bots and mixed tables with several humans. Bots use one basic randomized strategy with their own cards and public information; configurable difficulty and active-seat replacement are not implemented.

- Implementation: hub `6409a0c`, poker `0811d3c`, tic-tac-toe shared client `cba1afa`. All three Pages deployments succeeded. Migration `20261118225058` is applied; local and hosted history agree.
- The complete local release command passes: unit checks/builds in all three repositories, lobby/security/room/poker/bot integration, legacy upgrade replay, and all 23 Chromium browser scenarios (2.1 minutes). All 23 scenarios also pass in Firefox (2.3 minutes).
- Published solo bot play, mixed two-human/two-bot play with host departure, and complete tic-tac-toe regression pass. The first mixed run hit a GitHub Pages navigation timeout before lobby creation; its focused rerun passed in 29.3 seconds without application changes.
- Local bot fixtures additionally complete a one-human/five-bot hand, check chip conservation and private cards, reject nonhost and in-game bot management, race human/bot final-seat allocation, verify no bot Auth accounts, preserve human ownership, and close code-only tables when the last human's lease expires. Closed rooms stop bot actions.
- Upgrade replay preserves and completes an active pre-bot poker hand and continues legacy tic-tac-toe. Generated human references retain Auth foreign keys; hosted checks find no incorrect references. Browser roles cannot read the bot registry, execute the shared action helper, or invoke bot management without a session. Advisor findings remain the documented guest-access/password/private-table notices; no new error findings occur.

Bot turns use existing server reads/actions and cleanup, with a two-second target delay and no external AI service. No paid project, branch, plan, or runtime was added. Physical-device and Safari bot play remain unverified; automated narrow-screen and independent-browser coverage passed. The fixed chip/blind/turn settings remain unchanged until milestone 8.3.

## Milestone 8.3 completion

Configured Hold’em is live. Hosts select starting chips, a supported blind level, turn time, 2–6 total seats, and no/one/three rebuys per player before creating a room. Guests see the agreed rules before starting. Rules remain locked for that room, and valid hosting preferences also save locally. Defaults remain 1,000 chips, 10/20 blinds, 30 seconds, and no rebuys. See the [settings and rebuy contract](poker-contract.md#configurable-tables-83).

- Implementation: hub `f857aa6`, poker `b94941f`, tic-tac-toe shared client `2c3e51e`; deterministic recovery regression `7bb8b0b`. All three Pages deployments succeeded.
- Unit checks and production builds pass in all repositories. Lobby/security/room/poker/bot/settings suites, the API surface check, and isolated migration replay pass. Settings fixtures cover strict inputs, unchanged defaults, shared locked rules, custom clocks/blinds, bets above 6,000, duplicate/concurrent rebuys, issuance conservation, exhausted allowances, and bot rebuys under the same limits.
- All 25 local browser scenarios pass in Chromium (2.3 minutes) and Firefox (2.4 minutes). New coverage includes saved hosting preferences, shared server rules, refresh, a keyboard-operated voluntary rebuy, mobile validation, custom bot tables, and blocked preference storage.
- Three published Chromium scenarios pass (53.1 seconds): complete tic-tac-toe regression; custom private-room rules, showdown and rebuy; and narrow-screen validation/custom bot settings with refresh. These automated checks do not establish physical-device, Safari, or assistive-technology behavior.
- Initial regression runs exposed an outdated lobby-summary assertion and a rematch test that relied on heartbeat timing while deliberately holding a response. The expectation now includes the rebuy policy and locked rules. Recovery is triggered explicitly before delivering the stale snapshot; the affected case passes in both engines. Runtime rematch behavior is unchanged.
- Migration `20261118232617` is applied and hosted/local history agrees. Upgrade replay continues an active default-rule hand through the new migration using the old public action endpoint. Hosted checks confirm every existing poker room received its original defaults, with no guest rule-edit, ledger-read, or internal rebuy-helper grant. Old clients can continue default tables and receive a refresh prompt for custom rules.

Rebuys refill only empty stacks between hands, require the current hand/revision, and record each fixed starting-stack issuance in a private ledger. Humans choose whether to rebuy; eligible bots do so automatically. The bounded maximum table supply is 240,000 play chips. Advisor findings remain the documented guest-access/password/private-table notices; the existing local image/development-tool notices remain unchanged. No paid resource, project, plan, or external service was added. Additional poker modes were not part of this release.

## Embedded game fixes and Board Game Night merge

- Game Hub fixes `1b53b78f56436e974d4f9b5f03abf3d50f7d2349` and Board Game Night merge `36dbc1cc878419dbfb614f494ca0792175cfe04e`. The merge matches the tested hub source tree `1cfdd77d2b6928483064c148fdca27809977000e`. [GitHub Pages deployment](https://github.com/Kumori1313/game-hub/actions/runs/49681601748)
- Browser verification used Playwright 1.65.1 and Chromium 159.0.8154.6 against local Supabase.
- Embedded clients tested at Prop Hunt `3c830e0a1c9d636ceb6020106725a2b0885d9f45`, Sniper Duels `e34d36e01b971c5e12cb84a4b890d3cbfa1ec0df`, and Board Game Night `59b0cb4f89964bc0a3cf5bd3f59fa0f930823217`.
- Release matrix checkouts were Tic-Tac-Toe `245ebb204fc6ebcd92d65dcdfec5cc537a8a38b8`, Poker `dfde121d3fadd2c21f1eff3ad47bd85cfb7677f5`, and Relay Room `68a18c37b33b692b78d3066333385687d0bd48d8`.
- All four Prop Hunt and Sniper Duels browser tests passed across WebRTC and relay, including delivery of the host departure reason to Prop Hunt. The Sniper Duels unit test also covers relay readiness when a guest lane fails at setup or disconnects mid-match.
- All eight Board Game Night migrations applied to local Supabase. The Board Game Night API and 68 game rules and SQL replay tests passed. The backend surface, shared rooms, security, Last Shell, Don't Jinx Larry, and embedded-game API checks passed.
- All seven Board Game Night Chromium scenarios passed. They completed all six games and covered rematching, changing games in the same lobby, playing with bots, refreshing mid-match, and forfeiting on departure.
- `npm run test:release` passed the builds and backend checks. Its Chromium suite recorded 26 passes, 19 opt-in skips, and one Relay Room failure. The [Relay Room test](../tests/browser/relay-room.spec.js#L100) expects layout generator version 8, while the tested Relay Room commit reports version 14.

## Board Game Night production rollout

- Production Supabase applied the eight Board Game Night migrations (`20261215200000` through `20261215200700`) with the earlier Don't Jinx Larry dispatcher migration (`20261215150000`). The Board Game Night catalog row and all six games are enabled. Don't Jinx Larry remains disabled.
- The activation build used Game Hub `4fc3f0f1a2f869cc5c9c51ab01767df86a233c95` and the published Board Game Night client `59b0cb4f89964bc0a3cf5bd3f59fa0f930823217`. [Game Hub Pages deployment](https://github.com/Kumori1313/game-hub/actions/runs/49684970079) and [Board Game Night client deployment](https://github.com/Vortezler/board-games/actions/runs/49678114050)
- One hosted smoke test passed in Chromium 159.0.8154.6 with two anonymous sessions. It checked the public listing and six game choices, joined a code-only lobby, finished Drop Four across both game frames, verified both results, and left the test lobby.

## Sling Fight production rollout

- Sling Fight `22c179fa85ee15ea69af0fe6a3170b48e92b94a0` and Game Hub `84895c4efeb14c6bb3ec5f8a7832c856e207dc3f` deployed successfully. [Sling Fight Pages deployment](https://github.com/Kumori1313/sling-fight/actions/runs/50372700770) and [Game Hub Pages deployment](https://github.com/Kumori1313/game-hub/actions/runs/50427899920)
- Production Supabase applied `20261217231557` and `20261219014940`. The Sling Fight catalog entry is playable with 2–7 seats, and its Realtime and matchmaking use the shared Game Hub project.
- Playwright 1.65.1 and Chromium 159.0.8154.6 verified two production private matches from the published Hub using two independent guest sessions. A direct match and a match forced onto Supabase relay both started, accepted guest movement, and returned the guest to discovery when the host left.
- Sling Fight passed three Node test files, nine solo and controller Chromium scenarios including the training wall pin and slam, and one local seven-player Chromium scenario covering direct, mixed, and fully relayed matches. The local scenario checked public discovery, private join codes, the eighth-player rejection, direct reconnection, and host departure.
- The Hub release matrix used Tic-Tac-Toe `245ebb204fc6ebcd92d65dcdfec5cc537a8a38b8`, Poker `dfde121d3fadd2c21f1eff3ad47bd85cfb7677f5`, and Relay Room `68a18c37b33b692b78d3066333385687d0bd48d8`.
- The local release matrix passed the Hub and game unit tests and builds, plus all seven backend integration scripts. The Hub Chromium suite finished with 26 passes, 19 configured skips, and one failure. Relay Room left the guest’s Enter room button disabled after the host started, on the release commit and the pre-release Hub baseline `dce3145`.
- The standalone local API exposure check found the `cs_web_start` RPC from a separate local Counter-Attack Web migration. A production schema check confirmed that this difference is local. The local exposure check passed after accounting for the one development RPC.
- The shared backend grants a relay lease to one Sling Fight match at a time. Seven seats and mixed transport were tested locally. Published matches were tested in Chromium with two sessions.
