# 0178. Ingest acknowledges an answer only after it is committed, and takes over what a stopped consumer left

- **Status:** accepted
- **Date:** 2026-12-14
- **Deciders:** platform owner

## Context

- **Delivery from a Redis consumer group is at least once:** an entry read and not acknowledged is delivered again, to the same consumer or, through `XAUTOCLAIM`, to another. A pod can be killed between any two steps.
- **The stream is not durable:** it lives in a Redis that keeps nothing on disk (ADR 0163) and is capped at about 100,000 entries, and its entry ids start again when Redis loses it. The game's `answer_id` is stable (ADR 0148), and the same answer is always the same row (ADR 0168).
- **Two pods read it** (ADR 0168), and either can stop at any time: a rollout, a node taken back, a crash.

## Decision

- **One consumer group, `ingest`,** on `rb:answers`, each consumer named after its pod.
- **Acknowledged only after the commit:**
  - a consumer reads its own unacknowledged entries first (after a start, a restart under the same pod name, or any failed call), then new ones (`XREADGROUP >`, up to 100, waiting up to 2 s);
  - every 30 s it takes over the entries other consumers read and left unacknowledged for 60 s (`CLAIM_IDLE`, `XAUTOCLAIM`): a killed pod's batch is stored by another within about 90 s;
  - a batch is one `INSERT … SELECT FROM unnest(…) ON CONFLICT DO NOTHING` in one transaction (10 s at most), then one `XACK` for all its entries (3 s of its own). On any failure nothing is acknowledged, and the consumer reads its own entries again after a backoff (doubling from 0.2 s to 5 s, each wait drawn from the step's upper half).
  - The Redis client neither retries a command nor dials twice for one: a retried read could hide a reply lost on the way, and the loop's backoff is the only retry.
- **An entry that can never be stored is acknowledged and counted, never retried:** malformed, outside the partitions' window (ADR 0177), refused by Postgres for what it holds (SQLSTATE classes 22 and 23, found by storing the batch's rows one at a time), or deleted from the stream before it was stored. Logs name the field or the constraint, never a value.
- **A lost stream is made again:** when Redis answers `NOGROUP` (it restarted empty, or the stream was deleted), ingest creates the group from the stream's start (`MKSTREAM`, from `0`), so events the game wrote since are read too.
- **On SIGTERM,** the consumer starts no new read; it finishes the read in flight and the batch in hand, stored and acknowledged under their own deadlines, then leaves the group if nothing of its own is pending, in one Redis script (`XPENDING`, then `XGROUP DELCONSUMER` only if empty), all within 21 s, inside the pod's 30 s grace period. A pod that stops with entries pending leaves them to the other's takeover.

## Alternatives considered

| Option | Why not |
|---|---|
| Acknowledge on read (`NOACK`), or before the commit | A pod killed between the read and the commit loses the batch. |
| Deduplicate on the stream entry's id | Stream ids start again when Redis loses the stream (every `env up`); `answer_id` is the game's own and stable (ADR 0148). |
| A dead-letter stream for entries that keep failing | No such entry is known yet: the ones that can never be stored are acknowledged and counted already. Added when one is seen. |

## Consequences

- **Good:**
  - an answer that reached the stream is stored once, whatever crashes, redeliveries or takeovers happen (the integration tests kill a consumer before and after its commit);
  - a stopped pod's work is picked up by the other without anyone's help.
- **Bad / risks:**
  - **Entries Redis loses before ingest reads them are gone:** Redis keeps nothing on disk, so the minutes before a teardown, or before a Redis restart while ingest is behind, can be lost. `IngestBehind` tells only after 15 minutes. Letting ingest catch up before a teardown is [#454](https://github.com/levtovhaim/rarebit/issues/454).
  - **An entry that is always refused but not as malformed** (a reply Redis can't parse, say) fails its batch every time: the consumer backs off and retries, and its pending count grows until `IngestBehind` fires.
  - `gone` is counted only for an entry ingest saw: one trimmed from the stream before any consumer read it leaves no trace but a lag that drops.
  - A failover of Redis between the commit and the `XACK` can deliver a batch again; the rows are the same, counted `duplicate`.

## How we'll know it was right

- `ingest_entries_total{result="duplicate"}` stays a small share of `stored`, and `ingest_entries_redelivered_total` stays near 0 outside rollouts.
- The integration tests (`make ingest-integration`) keep proving one row per answer through kills, takeovers, a lost stream and a drain.
