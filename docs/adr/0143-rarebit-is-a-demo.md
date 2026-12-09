# 0143. Rarebit is a demo: prod runs while someone works on it or shows it, so a shared link is usually down

- **Status:** accepted
- **Date:** 2026-12-09
- **Deciders:** platform owner

## Context

- **Prod exists only while it's used.** A person brings it up with `plat env up` (about 25 minutes) and takes it down with `plat env down` (about 20). If nobody does, the nightly teardown takes it down at 21:17 UTC, started by a CronJob in prod itself, unless the repository variable `KEEP_ALIVE_UNTIL` is later (ADRs 0049, 0075, 0118). While up it costs about $0.37 an hour, $0.56 when the account gets no spot nodes (`docs/cost.md`).
- **The game has an address people can share:** `https://<domain>` (ADR 0125). `down` leaves the domain's record pointing at a deleted load balancer, so between sessions the address answers nothing.
- **Nothing in play survives a teardown or a Redis restart:** Redis keeps the rooms in memory only (one replica, no snapshots, no append-only file; ADR 0019, #30). Postgres holds only the word lists, restored from its S3 backup on every `up` (ADR 0073): they're all that survives. Answers go only to the answers stream in Redis and end with it (#296 is about storing them).
- Issue #301 asked for the choice to be written down: a demo, with the README saying so, or a product, with an environment that stays up.

## Decision

- **Rarebit is a demo, not an always-on product.** Prod runs while someone works on it or shows it, and is down the rest of the time. A link to the game, shared at any other time, usually reaches nothing.
- **Showing it is a session:** `plat env up` about 25 minutes before, `KEEP_ALIVE_UNTIL` set past the demo's end if it runs past 21:17 UTC, and `plat env down` after (`docs/runbooks/eks.md`).
- **The README says so** near the top, so nobody shares the link expecting it to work.
- **The UI doesn't change.** While prod is down there's no page to show a notice on, and while it's up the game works.

## Alternatives considered

| Option | Why not |
|---|---|
| A product: a small environment that stays up | What it would take: an environment up all day, sized for its players rather than today's EKS prod; Redis persistence or a replica, so a restart doesn't end the games in play (#30); someone to answer the alerts that page at night; and a decision on who may play. #301's review estimated a single small service at roughly $15–30 a month; that figure wasn't priced here. Not chosen: the project is the platform and the way changes ship through it, and an always-on environment adds a standing cost and an on-call duty with no players to serve |
| Today's EKS prod, left up | About $270 a month at the spot rate ($0.37 × 730 hours), about $410 with on-demand nodes, against a credit balance that the hourly model is built to stretch (`docs/cost.md`) |
| A holding page at the domain while prod is down | Something has to stay up to serve it (a bucket behind a CDN, or a Route 53 failover record to one), for a link that isn't promised to work; the README sets the expectation instead, at no cost |

## Consequences

- **Good:**
  - AWS spend stays at the hourly rate for the hours someone uses it, plus under a dollar a month for what's always on, the domain's hosted zone most of it (`docs/cost.md`);
  - no on-call: outside a session there's no service to keep up, and nobody is promised one;
  - nothing new to build: the nightly teardown, `KEEP_ALIVE_UNTIL` and the budgets already are the whole availability model.
- **Bad / risks:**
  - **A shared link fails without a word** outside a session: the browser shows a connection error, not an explanation. The README is the only place that says why.
  - **No figures build up across sessions:** the product counters (ADR 0141) live in prod's Prometheus, 24 hours in a pod's emptyDir, and the answers in Redis's stream, so both end with each teardown. They describe a session or a demo, not players over time, and rarity has nothing to learn from until answers are stored (#296).
  - **A demo needs about 25 minutes' notice,** the time `plat env up` takes.
- **Revisit** if the game is to have players of its own: the "product" row above is where that work starts.

## How we'll know it was right

Nobody is surprised by a dead link (the README says so before anyone shares one), and the month's spend in Cost Explorer matches the hours prod was up for sessions and demos.
