# 0152. Word-list keys are stored per normalizer build: each validator reads its own build's set, and a load keeps the last three

- **Status:** accepted; supersedes ADR 0014 in part (the content load rewriting every key, and the normalizer skew it leaves during rollouts) and ADR 0015 in part (a validator stays ready whatever keys are loaded)
- **Date:** 2026-12-10
- **Deciders:** platform owner

## Context

- **An entry's keys depend on the build of `native/hebrew-normalize` that computed them:** the library's version and the Unicode version of its tables. `serve` normalizes each answer with its own build and compares it with the stored keys.
- **Until now `validator migrate` rewrote every key with its own build** and replaced the lists (ADR 0014). During a rollout, or a rollback, the pods on the other image normalize answers with the other build: when the two builds normalize a word differently, lookups miss (the answer goes to the vote) or match the wrong entry until the rollout ends. Only a metric and a warning showed it (ADR 0015, [issue 24](https://github.com/levtovhaim/rarebit/issues/24)). A rollback that skips the migrate Job (`kubectl rollout undo`) left the old pods on the newer build's keys for as long as it lasted (ADR 0018).
- **The library's rules haven't changed yet** (0.1.0, Unicode 16.0.0 since the first load), so no rollout has hit it. The first change to them would, on every one of about 30,000 entries.
- **Constraints:** `validator migrate` is the only writer, under an advisory lock (ADRs 0014, 0016); migrations are forward only, and an older image must keep working with a newer schema (expand, then contract: ADR 0016); `serve` should hold only `SELECT` (ADR 0014), so the pods can't record which build they run.

## Decision

- **A key set per build.** `word_lists` and `words` carry a `key_version`, `<normalizer>+unicode-<unicode>` (today `0.1.0+unicode-16.0.0`), which is part of the primary key and of every lookup index. A table `key_sets` has one row per stored set, with the content load that wrote it.
- **`migrate` rewrites only its own build's set**, in one transaction as before; the other builds' sets stay for the pods that read them. Categories are shared and follow the latest load: a category whose file is gone is retired, and its lists leave every set, since no build serves a retired category.
- **Each validator reads only its own build's set:** every lookup, the category list and the word counts filter on the binary's key version.
- **A validator is ready only when its build's set exists.** A new image whose migrate hasn't run, or whose set was pruned, stays unready: a rollout keeps the old pods serving instead of sending answers to pods that would miss every one. `/readyz` logs `no word-list keys for this build's normalizer (...)`.
- **A validator whose build's set came from an earlier load than the latest stays ready** (the old pods of a rollout, or a rollback that skipped its migrate): its answers match with its own build's keys, on the lists as of that load. `validator_content_normalizer_mismatch` is 1 on it and `/readyz` logs a warning; the `ValidatorNormalizerMismatch` ticket after 15 minutes now means "content behind", not "wrong matches".
- **Each load keeps the three most recently loaded sets** (`content.KeepKeySets`): its own and the two loaded before it. A rollout runs two builds side by side; a third covers a rollout that starts before the previous one finished. Older sets are removed in the same transaction, and `migrate done` logs them in `key_sets_pruned`.
- **A rerun is still a no-op** when the latest load had the same files and wrote this build's set.
- **Migration 0002 is the expand step.** The lists already in the database become the set of the build that loaded them (from the latest `content_loads` row), so the first `migrate` of this image changes nothing. The new columns default to `''`, so an image from before 0002 can still run its migrate after a rollback: its lists carry `''`, which no newer image reads and the next newer load removes.

## Alternatives considered

| Option | Why not |
|---|---|
| Keep one set and only detect the skew (until now) | Every change to the library's rules would miss or mismatch answers for a whole rollout, and the metric only says so while it happens. |
| Fail readiness on any mismatch | When the new migrate commits, every old pod would go unready at once, before any new one is ready (ADR 0015's reason). With a set per build, only pods with no set at all go unready. |
| Prune by the builds that are running: each pod records its build in Postgres | `serve` would need write access (ADR 0014 keeps it read-only), player-facing pods would write on a timer, and stale rows need their own expiry rule. Keeping the last three is simple, and a set is a few MB. |
| A separate per-build key table beside `words` | Older images could go on reading `words` unchanged, but every load keeps two tables in step and every lookup joins them. The columns plus the `''` default give older images the same compatibility. |
| The number of sets as a setting | A knob nobody tunes; a constant with its reason is easier to review. |
| The word lists in each pod's memory (ADR 0015's alternative) | Would sidestep the database's keys, but is a separate decision about the hot path; revisit it there. |

## Consequences

- **Good:**
  - a change to the library's rules rolls out, and back, without a window of missed or mismatched answers;
  - a new image without its migrate never takes traffic, instead of answering against another build's keys;
  - the advisory lock, the one transaction per load and the no-op rerun stay as they were.
- **Bad / risks:**
  - up to three copies of the lists: about 30,000 entries each today, a few MB;
  - an older build's set holds the lists of its own last load: during a rollout that also changes content, the old pods answer from the older lists, and a category the new load adds has no entries for them (their answers there are `unknown`) until they're replaced;
  - migration 0002 rewrites `words` and rebuilds its indexes in one transaction: requests wait up to their 1 s `lock_timeout` and can answer 503 for its duration (about a second at today's size), once;
  - a rollback to an image from before 0002 whose migrate reloads (its files differ) deletes every set's lists for each category (it doesn't know the key versions) and writes unlabeled ones; the newer pods still running read an empty set until the rollback replaces them, and their answers go to the vote. Only past this release, and only during that rollback;
  - an image from before 0002 reads every set: the first change to the library's rules must ship after this release has reached every environment (promotion goes build by build, so it does);
  - four builds in flight at once: the fourth load prunes the oldest set, and pods still running it go unready while the others serve.
- **Follow-ups:**
  - contract: drop the `''` default once no image from before 0002 can be deployed (the main repositories keep the newest 50 images, ADR 0036);
  - a stalled rollout (new pods unready because their migrate didn't run) shows as a Deployment that doesn't progress, not as `ValidatorNotReady`, which needs every pod down: the runbook says where to look.

## How we'll know it was right

At the first change to the library's rules, `validator_content_normalizer_mismatch` is 1 on the old pods only while the rollout runs, the share of `unknown` answers (`validator_answers_total`) doesn't move, and a rollback with its migrate leaves both builds ready. If three sets turn out too few (a pod going unready with `no word-list keys` while its rollout is still running), raise `KeepKeySets`.
