# 0141. Anonymous product counters and a Product dashboard

- **Status:** accepted
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **Nothing showed how games go.** The game counted rooms opened (`game_rooms_created_total{type}`), rounds (`game_rounds_total`, no labels), seats given up (`game_leaves_total{when}`) and games with bots (`game_bot_games_total`). It didn't count games started or ended, how far they got, or where players dropped off. A room opened isn't a game played: many rooms never start.
- **#300** asks for three things: logs in one place (part A, ADR 0139), a synthetic canary in prod (part B), and these numbers (part C).
- **The privacy notice** (`apps/web/src/locales/he.ts` → `legal`, #328) says what the game keeps. Of the metrics, it says they are numbers only, with no nickname, answer or address. Anything per person (a player id, a session, a room code, a record per game) would need a new paragraph in it and a promise of how long it's kept.
- **The canary will play real games in prod**, through the same pods and the same code as players. Counted as players' games, it would add a started and a completed game every few minutes.

## Decision

Four counters in the game (`apps/game/src/metrics.ts`), counted by the engine:

| Metric | Labels | Counted when |
|---|---|---|
| `game_games_started_total` | `mode`, `canary` | a game's first round begins |
| `game_games_ended_total` | `mode`, `canary`, `outcome` | `completed`: the final ranking after the last round; `ended_early`: the final ranking sooner (at most one player still in: the others left or were out on strikes; or no person in a game with bots); `abandoned`: the last person left during the game, and the room went with no ranking |
| `game_rounds_finished_total` | `mode`, `canary`, `round` | a round's results are written (the rounds `game_rounds_total` counts) |
| `game_leaves_in_round_total` | `mode`, `canary`, `round` | a seat is given up during a game (the leaves `game_leaves_total{when="game"}` counts) |

- **Every label value comes from a short fixed list.** `mode`: `private` (by room code), `public` (quick play with people), `bots` (any game with bots in it, a rematch of one included). `canary`: `"true"` or `"false"`. `round`: two digits, `"01"` to `"10"`, then `"11+"` for every later round (`MAX_ROUNDS` goes up to 30), so the values sort in round order as text, which is how Grafana's bars and Prometheus's output order them. `outcome`: the three above. A round counter has 3 × 2 × 11 = 66 series at most; all four together, 156 at most (6 + 18 + 66 + 66).
- **No label names a room, a player, a nickname, an answer or an address.** A unit test (`apps/game/test/product-metrics.test.ts`) plays a game and checks every `game_` metric: each label name must be on a short list, and no label value may be the game's room code, a player's id or nickname, or an answer. A new label is then a decision taken in that test, against the notice. `apps/game/src/metrics.ts` joins the notice's list of the code it describes. The notice's sentence on the metrics stays true as written, so its text doesn't change.
- **The canary's games are labelled, not left out.** A room's optional `canary` field (`apps/game/src/room.ts`) makes its game count under `canary="true"`. Nothing sets the field yet: the canary will set it when it opens its room. Every query on the Product dashboard has `canary!="true"`, so the panels are right before and after the canary arrives, and the canary's own games can still be read from the same counters.
- **New counters, old ones unchanged.** `game_rounds_total` and `game_leaves_total{when}` keep their series as they are: the integration tests and the runbook read them, and ADR 0131 documents the second. The new ones count the same events with more labels, so their sums match the old ones.
- **A "Product" dashboard** (`deploy/platform/dashboards/product.yaml`, loaded like the others, ADR 0055):
  - over the time range: games started, and the share of them completed, ended early and abandoned;
  - per hour: games started by mode, games ended by outcome;
  - the drop-off: the share of the games started that finished each round;
  - seats given up, by round;
  - completion by mode.

  `make deploy` checks that each metric its queries name is one the game registers (#352).

## Alternatives considered

| Option | Why not |
|---|---|
| Labels on `game_rounds_total` and `game_leaves_total` | It changes series that tests, the runbook and ADR 0131 read as they are. Adding counters costs a few series and breaks nothing |
| A record per game: the answers stream, or a table in Postgres | A row per game with its room and players is data about people's play that the notice doesn't cover, and it would need its own retention. Counters answer the questions asked |
| An analytics service or SDK in the web page | The notice promises no third-party analytics and no tracking, and the page loads files only from its own site |
| The round as a plain number, `"1"` to `"30"` | Up to 30 values, and `"10"` sorts before `"2"` in the dashboard's bars |
| Leave the canary's games out of the counters | Then the canary's games could not be read from the same panels. A label leaves both views to the query |
| Mark the canary by pod or by connection | The canary plays through the same pods as players, and a game outlives a connection: only the room knows whose game it is |

## Consequences

- **Good:**
  - how many games start, how many reach the end and where players drop off can be read at a glance, by mode;
  - counts only, within what the notice already says, and a test that keeps it so;
  - the canary can be counted apart by setting one field, with no change to the dashboard.
- **Bad / risks:**
  - Prometheus runs in the cluster, so the numbers go with it at each teardown: they cover the hours the platform is up. A longer history would need storage outside the cluster, which isn't planned;
  - each pod counts its own events and starts again from 0 when it restarts. `increase()` handles that, and sums across pods are right, but one pod's numbers alone mean nothing (a game can start on one pod and end on another);
  - a game cut off by the platform going down is started but never ended: started minus ended is the games still running or cut off;
  - the ratios are over a window: a game started before the range and ended in it counts as ended but not started, which matters little over 24 hours;
  - `game_games_started_total{mode="bots"}` and `game_bot_games_total` count the same starts.
- **Follow-ups:** the canary sets `canary: true` on its rooms (#300 part B).

## How we'll know it was right

The engine's unit tests play a private game to the end, a game a leave ends early, a game with bots the last person leaves, a quick-play game and a canary's game, and check the counts and the labels; the label test fails on a label that isn't on its list. `make deploy` finds every metric the Product dashboard names in `metrics.ts`. After a played game on kind or in prod, the Product dashboard shows it started and how it ended.
