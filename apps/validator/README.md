# validator

Checks a player's answer against the word lists in Postgres. It normalizes the answer with [native/hebrew-normalize](../../native/hebrew-normalize/README.md), linked in through cgo, so every component compares answers the same way. One Go binary, four modes:

| Mode | What it does | Runs as |
|---|---|---|
| `validator serve` | The HTTP API and the runtime endpoints | a Deployment |
| `validator migrate` | Applies the schema migrations, then loads `data/categories/*.json` into Postgres | a Job, before each rollout |
| `validator version` | Prints the git SHA | |
| `validator check-ready` | Exits 0 if the server on this host answers `/readyz` with 200 (reads only `VALIDATOR_ADDR`) | a health check where only a command works (compose) |

Decisions:
- [ADR 0013](../../docs/adr/0013-validator-http-json-api.md): the HTTP/JSON API;
- [ADR 0014](../../docs/adr/0014-migrations-and-content-load-in-the-validator.md): migrations and the content load in this binary, as a Job;
- [ADR 0015](../../docs/adr/0015-validator-lookups-from-postgres.md): lookups straight from Postgres, timeouts, readiness;
- [ADR 0016](../../docs/adr/0016-own-migration-runner.md): the migration runner.

Operating it: [runbook](../../docs/runbooks/validator.md).

## API

`POST /v1/validate` with one answer:

```json
{"category": "country", "letter": "א", "answer": "אוסטריה"}
```

The answer comes back `valid`, `invalid` or `unknown`. The game sends unknown answers to the room vote.

| Result | Extra fields | Example |
|---|---|---|
| `valid` | `match`: `exact`, `variant` (full or defective spelling) or `fuzzy` (a one-letter typo, 4+ letters); `entry`: the word-list entry | אסטריה → `variant`, entry אוסטריה |
| `invalid` | `reason`: `wrong_letter`, `empty` (nothing left after normalizing), `too_long`, or `refused` (a word of a category this one refuses, ADR 0194; the game shows the player why) | ישראל for the letter ב → `wrong_letter`; תפוח in `food` → `refused` |
| `unknown` | | not in the list |

Every response carries `key`, the key the game compares answers by. For `valid`, it's the key of the entry that matched, so a `variant` or a `fuzzy` match gets the key its entry's correct spelling gets, and the two share their points in a game. For any other result, it's the answer's own normalized form (empty for `too_long`). When several entries match at the same step, the one first in byte order wins (as for suggestions, below), so an answer gets the same entry, and the same key, in every environment and in rarebit-cli.

The lookup order is the one the library's README prescribes, with one step added (ADR 0194):

1. **exact:** an entry of the category has the answer's key;
2. **variant:** an entry has its spelling key;
3. **refused:** an entry of a category this one `refuses` has either (`plant`, for `food` and `dessert`): `invalid`, with no vote. The whole answer, never a part of it: אורז is refused, אורז לבן isn't. It comes before the typo step because many plants are one letter from a dish (סלק, סלט), and after the category's own entries, so a word in both lists (חרדל) is valid;
4. **fuzzy:** an entry is a one-letter typo away, among those with the same first letter and a length within one (at most `VALIDATOR_FUZZY_CANDIDATES` of them, see Configuration);
5. otherwise **unknown**.

That's up to five indexed queries per answer, the category check included.

Errors from `/v1/validate` are JSON, `{"error": "<code>", "message": "..."}`:

| Status | `error` | When |
|---|---|---|
| 400 | `bad_request` | the body isn't `{category, letter, answer}` |
| 400 | `unknown_category` | the category isn't loaded, or isn't a valid id (`^[a-z][a-z0-9_-]{0,63}$`; checked before any query) |
| 400 | `bad_letter` | the letter isn't one of the 22 round letters (final forms never start a word) |
| 413 | `too_large` | the body is over 4 KiB |
| 503 | `unavailable` | Postgres failed or didn't answer within 3 s |
| 503 | `busy` | the replica was already serving `VALIDATOR_MAX_IN_FLIGHT` API requests; answered at once, before the body is read, with `Retry-After: 1` and `Connection: close`, so the retry opens a new connection and may reach another replica (ADR 0128). Every `/v1/*` route sheds this way; the runtime endpoints never do |

On a 502, 503 or 504, or a connection error, the game tries again within its budget, after the `Retry-After` (when there is one) plus a random pause; then, or after any other error, it treats the answer as `unknown` (apps/game/README.md → Calls to the validator). Other paths and methods (a `GET` on `/v1/validate`, say) get Go's plain-text 404 or 405.

`POST /v1/suggest`, with the same body, finds the entry closest to an answer that matched nothing, for the game's "did you mean …?" (ADR 0050). It answers `{"suggestion": "<entry>"}` or `{"suggestion": null}`:
- only for an `unknown` answer: valid and invalid ones get `null`, a refused word included;
- by edit distance (insert, delete, replace, or swap two neighbours), among entries with the same first letter;
- at most two edits from five letters on, one for four letters, none below;
- ties go to the entry first in byte order: the Hebrew alphabet's order, with a space, a geresh or a hyphen before any letter, the same in every environment whatever the database's collation.

Its errors are the same as `/v1/validate`'s, plus two 503s that keep it from crowding out validation: `busy` (with `Retry-After: 1`) when four lookups are already running on this replica, and `timeout` when one takes over 800 ms. The game shows nothing for either and doesn't retry.

`POST /v1/words` picks answers for the game's bots (ADR 0127). The game asks once at the start of each round in a game with bots:

```json
{"category": "country", "letter": "א", "count": 3}
```

It answers with up to `count` distinct entries of the category whose key starts with the letter (the first-letter rule `/v1/validate` applies, so each one validates as an `exact` match), picked at random on each call:

```json
{"words": ["אוסטריה", "ארגנטינה", "אירלנד"]}
```

Fewer when the letter has fewer entries, and `{"words": []}` when it has none. One indexed query after the category check: a (category, letter) group is small (`VALIDATOR_FUZZY_CANDIDATES` at most), so ordering it by `random()` is cheap. No rarity in the reply yet. Its errors are `/v1/validate`'s: `bad_request` also when `count` is missing or outside 1–8 (or not a whole number), `unknown_category` for a retired category too, `bad_letter`, `too_large`, and `unavailable` when Postgres failed or didn't answer within 3 s. The game gives its bots no words on any error and doesn't retry.

`GET /v1/categories` lists what a round can use: every live category, with the round letters that have at least `min_letter_words` (3) entries in it, in alphabet order. A letter with fewer entries isn't listed, so the game never picks it for that category. Retired categories, and categories with no such letter, don't appear.

```json
{"categories": [{"id": "country", "name": "ארץ", "kind": "regular", "letters": ["א", "ב", "ג"]}], "min_letter_words": 3}
```

The game caches it; it changes only with a content load. A 503 means Postgres failed or didn't answer within 3 s.

`GET /answer-counts.json` says how often each word was answered, per month (UTC) and category, in the last three months up to yesterday (ADR 0192). With `/voted-words.json` below, it's all the internet reaches, where an environment's Ingress names them (the server, kind); a scheduled job saves it in the repository.

```json
{"database": "0f0e0d0c-0b0a-4908-8706-050403020100", "months": {"2026-12": {"country": {"ישראל": 12, "צרפת": 3}}}}
```

It counts valid answers, and only keys an entry of that category has: nothing a player made up shows, a voted answer included. `database` is this database's own name, made once: a new database counts from zero under another name. Each pod asks Postgres at most once every 10 minutes and serves that answer meanwhile (`Cache-Control: public, max-age=600`). A 503 comes with `Retry-After: 30`: `unavailable` when Postgres failed or didn't answer within 3 s, which is served for 30 seconds, and `busy` past 16 requests for this path at once. Those slots are its own, not `VALIDATOR_MAX_IN_FLIGHT`'s, so nobody on the internet can hold the game's.

`GET /voted-words.json` lists the words that players accepted by vote and no list has yet, per category, with the number of games each was accepted in (ADR 0195). A scheduled job proposes them for the lists.

```json
{"words": {"city": {"כפר הנוער": 3}, "food": {"עוגת גזר": 2}}}
```

These are words as players typed them. The view `voted_words` (migration 0006) says which: accepted in two games or more, up to yesterday, in the spelling typed most; never in `famous` or `historical-figure`; nowhere what can be a person's full name: in the four categories of names no answer of several words, in `character` none with a listed first name or surname in it, elsewhere none with both; at most the 200 accepted last. It's cached, limited and refused exactly as the counts are, with 16 slots of its own.

## Runtime endpoints

| Endpoint | Meaning |
|---|---|
| `GET /healthz` | Liveness: the process serves HTTP. It never checks Postgres, so a database outage doesn't restart every pod. |
| `GET /readyz` | Readiness, on a connection of its own (not the request pool): 200 when Postgres answers within 1 s, the schema is at least at this binary's newest migration, the word lists were loaded at least once, and the database holds this build's key set (below). 503 while draining, before this image's first `migrate`, or while Postgres is unreachable. |
| `GET /metrics` | Prometheus: Go and process metrics, plus the ones below |
| `GET /version` | `{"version": "<sha7>", "normalizer": "<library version>", "unicode": "16.0.0", "go": "..."}` |

| Metric | Labels | Use |
|---|---|---|
| `validator_http_requests_total` | `route`, `method`, `code` | error rate per route (a 503 on `/v1/validate` means Postgres, or load shed: `validator_requests_shed_total` tells them apart) |
| `validator_requests_in_flight` | | API requests being served (`VALIDATOR_MAX_IN_FLIGHT` at most) |
| `validator_requests_shed_total` | `route` | API requests refused with 503 `busy` because the replica was full (ADR 0128) |
| `validator_http_request_duration_seconds` | `route`, `code` | latency |
| `validator_answers_total` | `result`, `detail` (the match or the reason) | the share of `unknown` answers shows thin word lists |
| `validator_suggestions_total` | `outcome`: `suggested`, `none`, `busy`, `timeout` | how often a "did you mean …?" finds a word; `busy` and `timeout` are lookups refused to protect validation |
| `validator_fuzzy_candidates_truncated_total` | `use`: `match` (the typo match), `suggest` (a "did you mean …?" lookup) | typo searches whose length band held more entries than `VALIDATOR_FUZZY_CANDIDATES`, so only the first ones (in byte order) were compared: a typo of a later entry came back `unknown`, or got no offer. Each one also logs a warning with the category, the letter and the limit. Expected to stay 0 ([runbook](../../docs/runbooks/validator.md#fix)) |
| `validator_draining` | | 1 during shutdown |
| `validator_content_normalizer_mismatch` | | 1 when the latest content load came from another normalizer build than this binary's: the pod answers with its own build's keys, on the lists as of that build's last load (ADR 0152). Expected on the old pods during a rollout; if it lasts, a rollout didn't finish or a rollback skipped its migrate |
| `validator_words_loaded` | `category` | word-list entries served per live category in this build's key set, counted on the readiness check's own connection when it first sees a load of that set (once per `migrate` of this build that changed the lists, per pod); no series before the first count. A retired category drops out; one that suddenly shrinks or reads 0 lost its file's words |

Logs are JSON on stdout. They never contain the answer text (player input) or the database password.

## Configuration

Environment variables, all checked at startup; the process exits with every problem listed if one is wrong.

| Variable | Default | Notes |
|---|---|---|
| `DATABASE_URL` | required | `postgres://user:pass@host:5432/db?sslmode=verify-full`; its format is checked at startup. In Kubernetes it comes from a Secret: `serve` connects as the read-only role `validator` (`rarebit-pg-validator`), `migrate` as the database's owner (`rarebit-pg-app`) (ADR 0155). `serve` logs the role it connected as (`database pool`, `db_user`). |
| `VALIDATOR_READER_ROLE` | empty | `migrate` only: the role `serve` connects as. `migrate` waits up to 2 minutes for it to exist, then grants it `SELECT` on the tables and views it owns in schema `public`, now and later ones, and checks it can't write (ADR 0155). Empty: no grants, for a database where `serve` and `migrate` share a role. |
| `VALIDATOR_INGEST_ROLE` | empty | `migrate` only: the role the ingest service connects as. `migrate` waits for it as for the reader role, then grants it `INSERT` on `ingest.answers` and the partitions' upkeep, nothing else, and checks it can do no more (ADR 0177). It must differ from the reader role and from `migrate`'s own. Empty: no grant. |
| `VALIDATOR_ADDR` | `:8080` | listen address |
| `VALIDATOR_DATA_DIR` | `/data` | `migrate` only: the directory that holds `categories/` |
| `VALIDATOR_MIGRATE_DB_WAIT` | `10m` | `migrate` only: how long it waits for the database to accept connections (0–30m), trying again after 1 s, 2 s, 4 s … then every 10 s. A wrong password or database name fails at once. On a fresh cluster the Job starts before Postgres exists; waiting inside one pod keeps the Job's retries for real failures |
| `VALIDATOR_MAX_ANSWER_RUNES` | `64` | longer answers are `invalid`/`too_long` (1–256) |
| `VALIDATOR_FUZZY_CANDIDATES` | `500` | the most entries compared for a typo or a suggestion (1–5000): those of the category and the answer's first letter within its length band, the first ones in byte order. The word-list check (`data/tools/check_data.py`) reads this default and refuses a category with more words than it under one letter, so with the default nothing is ever cut; a lower value can cut, and `validator_fuzzy_candidates_truncated_total` counts it. rarebit-cli mirrors the default (`kFuzzyCandidates`). |
| `DB_MAX_CONNS` | `10` | request pool size per pod (1–100); the readiness check uses one connection more |
| `VALIDATOR_MAX_IN_FLIGHT` | `32` | API requests served at once per pod (1–1000, and at least `DB_MAX_CONNS`): up to `DB_MAX_CONNS` of them on a connection, the rest waiting for one; the next one is shed at once with 503 `busy` and `Retry-After: 1` (ADR 0128) |
| `VALIDATOR_DRAIN_DELAY` | `5s` | how long `/readyz` fails, with keep-alives off, before the server stops accepting connections |
| `VALIDATOR_SHUTDOWN_TIMEOUT` | `20s` | how long in-flight requests get after that |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, `error` |

Fixed timeouts (ADR 0015): 3 s per API request (`/v1/validate`, `/v1/words`, `/v1/categories`; 800 ms for `/v1/suggest`), 1 s per readiness check, 2 s per new connection or dial. In Postgres: `statement_timeout` 2.5 s and `lock_timeout` 1 s on the request pool.

On SIGTERM the process:
1. fails `/readyz` and turns keep-alives off, so every response closes its connection and clients reconnect to other pods;
2. keeps serving for the drain delay, while the endpoints and the load balancer catch up;
3. stops accepting connections and waits up to the shutdown timeout for requests in flight;
4. closes its database connections (at most 3 s) and exits 0.

A second SIGTERM ends the process at once.

### Settings the chart must get right

- **The image has no shell or tools:** only `/validator`. An `exec` hook or probe (`sleep`, `sh`, `curl`) fails: a `preStop: exec: [sleep, ...]` hook logs `FailedPreStopHook`, and the pod gets SIGTERM at once.
  - Probes must be `httpGet` (`/healthz`, `/readyz` on port 8080).
  - For a pause before SIGTERM, use `lifecycle.preStop.sleep` (Kubernetes 1.30 and later), or better, no preStop at all: `VALIDATOR_DRAIN_DELAY` already keeps serving while readiness fails.
  - Where only a command can check health (docker compose), use `["/validator", "check-ready"]`: it exits 0 when the server on that host answers `/readyz` with 200.
- **Grace period:** `terminationGracePeriodSeconds` must be longer than any `preStop` sleep + the drain delay + the shutdown timeout + 3 s (28 s with the defaults and no preStop; Kubernetes' default is 30 s). Use either a `preStop` sleep or `VALIDATOR_DRAIN_DELAY`, not both.
- **Probes:** the readiness handler takes up to 1 s, so `timeoutSeconds` must be 2 or more (Kubernetes' default of 1 would time out first), with `failureThreshold` 3 or more so one slow check doesn't take a pod out.
- **Set `args`, never `command`:** `args: ["serve"]` for the Deployment, `args: ["migrate"]` for the Job. `command` replaces the image's entrypoint, and `command: ["/validator"]` with no args exits 2 (usage) and crash-loops.
- **TLS to CloudNativePG:** `sslmode=verify-full` needs the cluster's own CA, which isn't in the image's system bundle. Mount the cluster's CA Secret read-only and add `sslrootcert=/path/to/ca.crt` to `DATABASE_URL`, or every connection fails with an x509 error.
- **Each environment its own database:** two image versions against one database (previews sharing a dev database, say) overwrite each other's word lists on every migrate run.
- **Connection budget:** (the most pods at once, HPA maximum + `maxSurge`) × (`DB_MAX_CONNS` + 1) + the migrate Job + every other client must stay under Postgres `max_connections` (CloudNativePG default: 100).
- **Request budget:** replicas × `VALIDATOR_MAX_IN_FLIGHT` is what the validator serves at once; the game pods ask for up to their count × their own `VALIDATOR_MAX_IN_FLIGHT`. When the validator sheds for long, add replicas rather than raise its limit: a higher limit only lengthens the line for a database connection (ADR 0128 → How the limits relate).
- **Migrate connects directly to the primary** (CloudNativePG's `-rw` Service), not through a transaction-mode pooler such as PgBouncer: its advisory lock belongs to the session.

## `validator migrate`

1. Reads and checks every category file, before touching the database.
2. Takes a Postgres advisory lock, so two runs (a retried Job, two rollouts) wait for each other instead of racing. The whole run has 5 minutes; a run still waiting for the lock by then fails.
3. Applies the migrations in `internal/migrate/migrations/` that aren't applied yet, each in its own transaction. A migration edited after it was applied stops the run: add a new one instead. A migration waits at most 5 s for a table lock.
4. Replaces this build's key set in one transaction, so `serve` keeps answering from the old lists until it commits. A category whose file was removed is retired, not deleted: it's no longer served, its row stays for the tables that reference it, its lists leave every key set, and restoring the file brings it back. When the latest load had the same files and wrote this build's set, it changes nothing.
5. Keeps the three most recently loaded key sets and removes older ones in the same transaction (`key_sets_pruned` in the `migrate done` line).
6. With `VALIDATOR_READER_ROLE` set, grants that role `SELECT` on every table and view in `public` that its own role owns, revokes anything else on them, and sets default privileges so tables a later migration adds are readable too. Then it checks the role can read every one of them and can write none, nor create a table, and that it has no attribute besides LOGIN and is a member of no role: a superuser, a member of the owner (even without INHERIT) or a write granted to `PUBLIC` stops the run (`reader_role` in the `migrate done` line; ADR 0155). Tables someone else made by hand are left alone.
7. With `VALIDATOR_INGEST_ROLE` set, calls `ingest.grant_writer`: the role loses everything it held on the tables and sequences of the schemas `ingest` and `public` and on the functions of `ingest`, then gets `USAGE` on `ingest`, `INSERT` on `ingest.answers` and `EXECUTE` on `ingest.maintain_partitions()`. A role that could still do more stops the run: an attribute besides LOGIN, a membership, any other privilege on a table, view or sequence migrate owns (one granted to `PUBLIC` included), `EXECUTE` on another function migrate owns, in any schema, or `CREATE` in the database or any schema (`ingest_role` in the `migrate done` line; ADR 0177). The reader role gets nothing in that schema.
8. Then keeps the answers' monthly partitions (`ingest.maintain_partitions()`): last month's to two months ahead exist, months older than the 12 before this one are dropped (`answer_partitions_created`, `answer_partitions_dropped` in the `migrate done` line). A failure here only logs a warning: the ingest service keeps them too, at start and every hour, so it never holds up a content release.

**Key sets (ADR 0152).** An entry's keys depend on the build of `hebrew-normalize` that computed them, so the lists are stored once per build: `word_lists` and `words` carry a `key_version`, `<normalizer>+unicode-<unicode>` (`0.1.0+unicode-16.0.0` today), and `key_sets` names each stored set and the load that wrote it. `migrate` writes only its own build's set; `serve` reads only its own build's set, and is ready only once it exists. During a rollout that changes the library, the old pods keep answering with their own keys while the new ones use theirs, so no answer is normalized by one build and looked up among another's keys. Categories are shared: they follow the latest load.

Each load is recorded in `content_loads` (time, word count, a SHA-256 over the files, normalizer and Unicode versions). A new library version writes a new key set even if the files didn't change.

If the Job's pod or node disappears mid-run, Postgres ends its session within about 30 s (idle timeouts, TCP keepalives), which frees the lock for the next run.

## Build and test

cgo needs a C compiler and the library's archive. The validator builds on Linux; macOS should work (it links `libc++` there) but isn't verified yet; on Windows, build in WSL or in the image. `make validator-integration` also needs Docker.

```bash
make validator               # builds the library into native/build/hn-prefix, then go vet, go test -race, go build
make validator-integration   # the same tests plus the Postgres ones, against a throwaway postgres:18.7 container
```

The unit tests also run the check over the repository's own lists, from memory: every plant is refused as a food and as a dessert, those one letter from a dish included (unless the category lists it too, or a dish it's a spelling variant of), and every dessert is a food.

The Postgres tests cover:
- the migrate run, its lock and its checksums;
- every kind of lookup;
- refused categories (ADR 0194): exact and in another spelling, only for the category that refuses, and gone when its file stops naming them;
- the category list: each letter it lists has at least 3 words, the thinner ones are left out, and retired categories drop out;
- the bots' words: only the letter's entries of a live category, at most the limit, each once, in an order that varies between calls, and each a valid exact answer;
- retiring and restoring a category;
- key sets per build: a set stays while another build loads, each store reads only its own, a build with no set isn't ready, and loads keep the newest three; migration 0002 on lists an older image loaded, and a rollback to such an image;
- recovery after a database stall: a proxy that accepts connections and never answers, then forwards again;
- the read-only role (ADR 0155): `migrate` waits for it, then `serve` connected as it reads everything it needs (readiness, categories, every kind of lookup, the bots' words, a table a later migration adds) and every write is refused (insert, update, delete, truncate, create, alter, drop); a grant made by hand goes at the next run, tables someone else owns are left alone, and a role that can do more than read (the owner, a member of it with or without INHERIT, `pg_write_all_data`, a superuser, a role with CREATEDB) or a column write granted to `PUBLIC` stops the run.

The server's unit tests include load shedding: with every slot taken, each API route answers 503 `busy` with `Retry-After: 1` and `Connection: close` while the runtime endpoints still answer, and with real requests held in the database, the next one is shed at once and the slots serve again once they finish.

The binary is `apps/validator/build/validator`. It links the C++ library statically and, on Linux, the C++ runtime (`libstdc++`) dynamically. Set the version at build time with `-ldflags "-X main.version=<sha7>"`; without it, the binary reports the SHA the Go toolchain recorded, or `unknown`.

Run it locally against a database:

```bash
DATABASE_URL='postgres://app:<password>@127.0.0.1:5432/app?sslmode=disable' VALIDATOR_DATA_DIR=data \
  VALIDATOR_READER_ROLE=validator apps/validator/build/validator migrate     # as the owner; grants the reader
DATABASE_URL='postgres://validator:<password>@127.0.0.1:5432/app?sslmode=disable' \
  apps/validator/build/validator serve                                      # as the read-only role
curl -s -X POST localhost:8080/v1/validate -d '{"category":"country","letter":"י","answer":"ישראל"}'
```

## Container image

[`Dockerfile`](Dockerfile) builds in two stages ([ADR 0017](../../docs/adr/0017-validator-image-distroless-cc.md)):
- **The builder** (`golang:1.27.5-trixie`) builds the library and the binary.
- **The runtime image** (`gcr.io/distroless/cc-debian13:nonroot`) adds to its base:
  - the binary, as `/validator`;
  - the word lists, read-only, in `/data/categories` ([ADR 0018](../../docs/adr/0018-word-lists-in-the-validator-image.md)).

  The base has glibc and libstdc++, which the binary loads, plus OpenSSL, zlib, zstd, libgomp, tzdata and CA certificates, which it doesn't. It has no shell and no package manager.

Both base images are pinned by digest. The build needs BuildKit (Docker's default builder since version 23): the context is the repo root, limited by [`Dockerfile.dockerignore`](Dockerfile.dockerignore) to the library's CMake files and sources, the validator's Go module, and `data/categories/`. Other builders get the root `.dockerignore`, which sends nothing. The image's version is HEAD's 7-character SHA, with `-dirty` when the tree has uncommitted changes.

```bash
make validator-image         # builds rarebit-validator:dev (VALIDATOR_IMAGE=... to rename it)
make validator-image-smoke   # builds it, then runs test/image-smoke.sh against a throwaway Postgres
```

The smoke test runs the image as Kubernetes will: `--read-only`, every capability dropped, `no-new-privileges`. It checks:
- the image: a numeric non-root user (65532), no shell, no world-writable, setuid or setgid files, at most 45 MB unpacked (42 MB today, about 16 MB compressed);
- `version` prints the same SHA as the image's revision label;
- `check-ready` fails when nothing is serving;
- `migrate`, as the database's owner, loads the word lists from the image and grants the read-only role, and a rerun changes nothing;
- the read-only role can't delete a word;
- `serve`, as the read-only role, gets ready (and logs that role), validates an answer and lists the playable categories, and `check-ready` succeeds inside the container;
- SIGTERM drains and exits 0.

It runs on Linux and in WSL. The JSON body goes to curl as bytes on stdin, so it also works where arguments get re-encoded (Git Bash).

Running it:
- **Deployment:** the default arguments are `serve`.
- **migrate Job:** the same image with `args: ["migrate"]`.
- **Pod spec:** `runAsNonRoot: true` and `readOnlyRootFilesystem: true` both work; the process never writes to disk.
