# Runbook: validator not ready, or `validator migrate` fails

- **Alert(s):** [`ValidatorNotReady`](#validatornotready) and [`ValidatorMigrateFailed`](#validatormigratefailed) (pages), [`ValidatorErrors`](#validatorerrors), [`ValidatorNormalizerMismatch`](#validatornormalizermismatch) and [`AnswerCountsNotSaved`](#answercountsnotsaved) (tickets), from [`deploy/platform/alerts/validator.yaml`](../../deploy/platform/alerts/validator.yaml).
- **Service:** [`catalog/validator.yaml`](../../catalog/validator.yaml)
- **Severity:** page (players' answers can't be checked)
- **Last fired on purpose:** 2026-12-01, on kind: `ValidatorMigrateFailed` (a migrate Job with a database URL that is not one: firing within a minute, resolved when the Job was deleted) and `ValidatorNormalizerMismatch` (the latest content load marked with another normalizer version for 16 minutes: firing after 15). `ValidatorNotReady` and `ValidatorErrors` (Postgres hibernated for 13 minutes, `cnpg.io/hibernation=on`, and `/v1/validate` called on a pod directly through a port-forward: Postgres stopped about 3½ minutes after the annotation, both pods went unready, `ValidatorNotReady` fired 5 minutes later, `ValidatorErrors` 10 minutes after the first 503s; both resolved once Postgres was back). Before that, 2026-11-24, locally:
  - Postgres paused under a running validator: `/readyz` → 503 `not_ready`, `/v1/validate` → 503 `unavailable`, both back to 200 after unpausing;
  - a proxy that stopped answering (the integration test): lookups and readiness served again 1.5 s after it recovered.

## What it means

`/readyz` is 503 when one of these holds:
- **draining:** the pod got SIGTERM. Expected during rollouts and node drains. It lasts `VALIDATOR_DRAIN_DELAY` plus up to `VALIDATOR_SHUTDOWN_TIMEOUT`.
- **not ready:** one of these:
  - Postgres didn't answer within 1 s;
  - the schema is older than this image's newest migration;
  - the word lists were never loaded (no successful `validator migrate` against this database);
  - the database has no key set for this image's normalizer build: this image's `validator migrate` hasn't run (ADR 0152).

`validator migrate` exits 1 with a JSON log line `"msg":"migrate failed"` and the cause in `err`.

## Impact on players

With no ready validator pod, the Service has no endpoints. The game treats every answer as `unknown` and sends it to the room vote: rounds still finish, but every answer needs a vote. New rounds start from the category list the game pods cached or shared; a game pod with neither can't start a round until a validator pod is ready ([game runbook](game.md)). In games with bots, the bots sit each round out while the validator is away, with no strike, and where no second person can vote, the answers it couldn't check are rejected with no strike either (ADR 0127): the game goes on, and nobody is eliminated by the outage. Nothing is lost, and validation works again as soon as one pod is ready.

A ready pod that answers 503 `busy` with `Retry-After: 1` (and closes the connection, so the retry may reach another replica) on any `/v1/*` route is shedding load: it was already serving `VALIDATOR_MAX_IN_FLIGHT` requests (ADR 0128). `validator_requests_shed_total{route}` counts them and `validator_requests_in_flight` shows how full the pod is. The game tries a shed answer again after the `Retry-After` plus jitter, within its budget; what it can't check goes to the vote. Lasting shedding means more answers than the replicas serve: add replicas (`replicas` in `deploy/apps/validator/values.yaml`), and keep replicas × `DB_MAX_CONNS` well under Postgres's `max_connections`. Raising `VALIDATOR_MAX_IN_FLIGHT` only lengthens the line for a database connection.

A ready pod whose `/v1/suggest` answers 503 `busy` or `timeout` (`validator_suggestions_total{outcome=~"busy|timeout"}`) is a different thing: it refuses "did you mean …?" lookups to keep validation fast (ADR 0050), and only the offers are missing. Lasting `timeout`s mean slow Postgres queries; check `validator_http_request_duration_seconds` for `/v1/validate` too.

## Diagnose (first 5 minutes)

1. Is it every pod or one? Every pod points at Postgres, the schema or the content load. One pod points at that pod (its node, its network).
   ```bash
   kubectl -n <namespace> get pods -l app.kubernetes.io/name=validator
   kubectl -n <namespace> describe pod <pod>      # readiness probe failures in Events
   ```
2. The reason is in the pod's log (JSON): `"msg":"not ready"` with `err`.
   ```bash
   kubectl -n <namespace> logs <pod> --since=10m | grep -E '"level":"(WARN|ERROR)"'
   ```
   - `timeout: context deadline exceeded`, `connection refused`, `no such host`: Postgres is down, overloaded or unreachable. Check the database's own pods, and NetworkPolicies.
   - `relation "schema_migrations" does not exist`: never migrated; see the migrate Job.
   - `the schema is at migration N and this binary needs M`: this image is newer than the schema; the migrate Job for this release didn't run or failed.
   - `no word lists loaded yet`: the schema exists but no content load finished.
   - `no word-list keys for this build's normalizer (<key version>)`: the lists were loaded, but by an image with another build of `native/hebrew-normalize`; this image's migrate hasn't run. In a rollout that changes the library, the new pods wait here while the old ones keep serving with their own keys: the rollout stalls instead of answering wrongly. Run this image's migrate Job (step 3).
   - `permission denied for table schema_migrations` (or another table): the validator reads as the role `validator`, which only `migrate` grants (ADR 0155), and no migrate of an image that grants it has finished against this database: the Job failed, or the image predates the grant (only during the first rollout of the change, until its promotion). Step 3; a rerun of the Job grants it. `"db_user"` in the pod's `database pool` line says which role it connects as.
   - `password authentication failed for user "validator"`: the role's password isn't the one in the Secret `rarebit-pg-validator`. CloudNativePG sets it from that Secret (`cnpg.io/reload`); its Cluster status lists a role it couldn't reconcile: `kubectl -n <namespace> get cluster rarebit-pg -o jsonpath='{.status.managedRolesStatus}'`.
   - `validation failed`, `suggestion failed`, `picking words failed` or `listing categories failed` (level ERROR): a request to `/v1/validate`, `/v1/suggest`, `/v1/words` or `/v1/categories` hit a Postgres error; the cause is in `err`.
3. The migrate Job:
   ```bash
   kubectl -n <namespace> get jobs -l app.kubernetes.io/name=validator-migrate
   kubectl -n <namespace> logs job/<migrate-job>
   ```
4. Locally (docker compose or a shell): `curl -s localhost:8080/readyz` and the process's stdout.

A ready pod that logs `serving this build's word-list keys from an earlier load: the latest load came from another normalizer build` (WARN, with `latest` and `running`) answers with its own keys, on the lists as of its build's last load (ADR 0152). That's expected on the old pods while a rollout that changes the library runs; if it lasts, see [`ValidatorNormalizerMismatch`](#validatornormalizermismatch).

## Alerts

Each alert links to its section here (ADR 0100). A page is `severity: critical`, a ticket `severity: warning`; [alerts.md](alerts.md) says where they go and how to silence one.

### ValidatorNotReady

No validator pod in the namespace has been ready for 5 minutes. Every answer goes to the room vote (Impact on players). Diagnose step 1 tells Postgres, schema and content load apart; then Fix by the error in the log. On a new environment, the first migrate waits up to 10 minutes for Postgres (ADR 0056), so the alert waits until the Deployment is 10 minutes old (ADR 0113): a validator that never gets ready pages 15 minutes after its Deployment was created, and a migrate that gives up fires [`ValidatorMigrateFailed`](#validatormigratefailed) on its own. Check the migrate Job before anything else.

### ValidatorErrors

More than 5% of `/v1/validate` requests have answered with a 5xx for 10 minutes. A 503 `unavailable` is Postgres not answering within its timeout; a 503 `busy` is load shedding (`sum(rate(validator_requests_shed_total{route="/v1/validate"}[5m]))`: no log line, see What it means above); a 500 is a bug, with the request's log line. `sum by (code) (rate(validator_http_requests_total{route="/v1/validate"}[5m]))` splits the codes, and the shed counter tells the two 503s apart. Those answers count as unknown and go to the vote, so rounds go on.

### ValidatorMigrateFailed

The migrate Job's Failed condition: it ran out of retries (`backoffLimit`) or time (`activeDeadlineSeconds`). New pods of a new image stay unready on the old schema; on a new environment, no validator is ever ready. Read the Job's log (`"msg":"migrate failed"` and its `err`), then Fix below. The Job's name is a hash of its pod template, so a fix that changes the image or its values makes a new Job; to rerun the same one, delete the failed Job and let Argo CD create it again (state-changing: a human runs it in a shared environment, rule 2).

### ValidatorNormalizerMismatch

For 15 minutes, a ready validator pod has served word-list keys from an earlier load than the latest one, because the latest load came from another build of `native/hebrew-normalize` (ADR 0152). Answers still match correctly: each pod reads only its own build's keys. What can be stale is content: a list change loaded only by the other build doesn't reach this pod. Usual causes: a rollout that changed the library didn't finish (the new pods are unready on `no word-list keys for this build's normalizer`, Diagnose step 2), or an older image's migrate ran last, as after a rollback. Check that the validator and validator-migrate run the same image (`deploy/envs/<env>/*/image-tags.yaml`), then run the migrate Job of the current render: it rewrites this build's key set from the image's lists. The database keeps the three most recently loaded key sets, so a rollback to an image older than that waits unready until its own migrate runs.

### AnswerCountsNotSaved

Nobody got a 200 from `/answer-counts.json` in 3 days, on an environment that publishes it: the scheduled workflow [`answer-counts.yml`](../../.github/workflows/answer-counts.yml), which saves how often each word was answered on the branch `answer-counts` (ADR 0192), isn't running or can't reach the server. Players notice nothing, and nothing is lost yet: each run reads the last three months. Until one works, the counts since the last one are only on the server's disk.

1. What the workflow did last: `gh run list --workflow answer-counts.yml --limit 5`.
   - **No run in days:** GitHub isn't starting it. It turns a schedule off after 60 days without a commit in the repository (Actions → answer counts → **Enable workflow**), and drops some runs when it's busy. Start one by hand: `gh workflow run answer-counts.yml --ref main`.
   - **Red runs:** the last line of the log says why. `couldn't read https://…`: the next step. `isn't the counts`: the path serves something else, or a word list has a key with a character the script doesn't know (`ci/save-answer-counts.sh`). `couldn't write`: GitHub refused; run it again. `the branch answer-counts isn't there`: **don't start it by hand yet,** that makes an empty branch. Put the deleted one back first, below.
2. What the server answers: `curl -si https://tiktakot.app/answer-counts.json | head -c 600`. 200 with `"database"` is right. The web UI's 404 means the validator's Ingress is gone (`deploy/envs/ovh/validator/values.yaml`). A 502, a 504, or a 503 without JSON is Traefik's: no validator pod is ready, or the NetworkPolicy doesn't admit Traefik ([network-policies.md](network-policies.md)). A 503 `unavailable` is Postgres: the validator's log has `reading the counts failed` and the error.

That request resolves the alert by itself, for 3 days. It's fixed only when a run of the workflow is green.

**What was saved:** `git fetch origin answer-counts && git log --stat origin/answer-counts`.

**The branch was deleted, or its history rewritten:** GitHub still has its last commit for a while. `gh api "repos/levtovhaim/rarebit/activity?ref=refs/heads/answer-counts"` names it, in the newest entry's `before`. Put the branch back there: `git fetch origin <that commit> && git push origin <that commit>:refs/heads/answer-counts`.

**A count that can't be true** (someone was on the server): counts never go down by themselves, so revert the commit that brought it, on the branch: `git switch answer-counts && git revert <commit> && git push`. Stop whoever serves it first, or the next run saves it again.

### Words players voted in

No alert: a day with no new word is normal. The scheduled workflow [`voted-words.yml`](../../.github/workflows/voted-words.yml) reads `https://tiktakot.app/voted-words.json`, the words accepted by vote in two games or more, and keeps one pull request with the new ones, "data: add words the players voted in", from the branch `words/voted` (ADR 0195).

**Review it by hand; it never merges itself.** For each word: is it really in that category, is it how players write it, and is it nobody's private name? Then:

- **Turn a word down:** on the same branch, take it off the list "Voted in by players" and add it under its category in `data/voted-words-refused.json`. No spelling of it is proposed again. Closing the pull request turns nothing down: the next run opens it again.
- **A private name, or abuse:** never in the refused file, which would put it on main for good. [Its own steps](#a-private-name-or-abuse) are below.
- **Correct a word:** change it on that list. If the game takes the two for different words, turn the wrong one down too.
- A word of a category that's within another (a dessert is a food) is on both lists: change it on both.
- **Merge the exact commit you read,** since a run may add words while you read: `gh pr merge <number> --squash --match-head-commit <sha>`. Never turn on auto-merge: the next run then stops, and says so.

What's on that list and in the refused file stays as you leave it. Any other edit on the branch is undone by the next run, and `ci-ok` refuses it anyway.

It holds 40 new words at most, the ones of the most games first. The text says how many wait: merge or turn down what's there, and the next run brings them. "Words with no room" are left out because their letter is full in that category (500 words): split the category or raise the limit ([data/README.md](../../data/README.md#layout)).

#### A private name, or abuse

The order matters: a word that's still public is proposed again by the next run.

1. **Clear it in the database,** as its owner, on the server (a write: a person's step, CLAUDE.md rule 2). Take the category and the word from the pull request; write a geresh in the word twice (`''`). `UPDATE 2` or more is right, and `UPDATE 0` means the word or the category is mistyped:

   ```bash
   sudo k3s kubectl -n rarebit exec rarebit-pg-1 -c postgres -- psql -d app -c \
     "UPDATE ingest.answers SET typed = NULL WHERE category = '<category>' AND answer_key = translate('<word>', 'ךםןףץ ''׳-', 'כמנפצ')"
   ```

   The rows stay, and only the word as it was typed goes. For a dessert, clear it in `dessert`, and in `food` too if it was voted in there.
2. **Wait until it's gone** from `https://tiktakot.app/voted-words.json`: about 20 minutes, since each pod keeps its answer for 10 and so may a cache on the way.
3. **Take it off the branch's list** (a dessert: off both), and add it nowhere.
4. **Take it out of the pull request's text too:** a squash merge makes that text main's commit message. Edit it by hand, or let the next run write it again (`gh workflow run voted-words.yml --ref main`).
5. Read the change and the text once more, then merge. If it was the only word, close the pull request and delete the branch.

**What this doesn't undo:** GitHub still has the word in the branch's earlier commits, in the text's edit history, and for 3 days in the run's artifact. Whoever has the link can read them; to remove them, ask GitHub's support. And the word comes back if players vote it in again, in two more games: then repeat these steps.

#### A red run

A red run changes nothing it didn't finish, and the next one catches up. Its last lines say why:

| The line | What to do |
|---|---|
| `couldn't read https://…` | The same path to the server as the counts': [step 2 above](#answercountsnotsaved), with `/voted-words.json` |
| `nothing proposed`, after a line that names a word or a category | The server's answer isn't of the form the job takes. A new category the repository doesn't have yet passes with the next promotion; anything else, treat as a server that says what it shouldn't |
| `the lists with the new words don't pass the check` | The lines above it, from `check_data.py`, name the file and the word. Mostly an edit on the branch: correct it there |
| `#<number> has auto-merge on` | Turn it off (`gh pr merge <number> --disable-auto`), then run it again. Nothing was written |
| `the branch words/voted was at … when the words were collected` | Someone changed the branch while the job ran, and that edit stays. Nothing was written, and the next run starts from there |
| `the change is more than added words` | Main moved while the job ran: the next run starts from there. Twice in a row is a fault in the script |
| `couldn't …` about the branch or the pull request | GitHub refused; run it again. "Not found" from the token step: the promoter App's key or its installation ([previews.md](previews.md#diagnose-first-5-minutes)) |
| No run in days | As for the counts: Actions → voted words → **Enable workflow**, or `gh workflow run voted-words.yml --ref main` |

A word that was merged by mistake: remove it from the list and add it to `data/voted-words-refused.json` in one pull request, or the job proposes it again.

## Fix

Match the error in the log:

| Error | Cause | Fix |
|---|---|---|
| `invalid configuration` | an env var is missing, out of range, or `DATABASE_URL isn't a valid Postgres URL`; the message lists each problem | fix the value in the chart (a PR), or the secret it comes from (SSM, through External Secrets: state-changing, see below) |
| `no category files in <dir>/categories` | `VALIDATOR_DATA_DIR` isn't `/data`, or the image was built without `data/categories/` | fix the value in the chart, or `apps/validator/Dockerfile` / `Dockerfile.dockerignore` and rebuild (a PR), then rerun the Job |
| `exec /validator: no such file or directory` at container start | the binary's dynamic loader or C library is missing: a wrong runtime base image (ADR 0017) | rebuild from the Dockerfile as committed; check that the runtime stage is `distroless/cc` |
| `GLIBCXX_… not found` or `GLIBC_… not found` at container start | the builder's Debian release is newer than the runtime image's | move the builder and the runtime base to the same Debian release (ADR 0017), rebuild |
| `FailedPreStopHook` in the pod's events, or exec probes failing | the image has no shell or tools: an `exec` hook or probe can't run | `httpGet` probes; `lifecycle.preStop.sleep`, or no preStop (apps/validator/README.md → Settings the chart must get right) |
| `<file>.json: ...` | a category file the loader rejects (it reads every file before touching the database) | fix the file in a PR (`python data/tools/check_data.py` shows most problems), then rerun the Job |
| `<file>.json: refuses "x", which isn't another category` | the file's `refuses` (ADR 0194) names an id with no file, or its own: the refused category was renamed or removed, or the id has a typo. Nothing was loaded | correct `refuses`, or bring the file back, in a PR; then rerun the Job |
| `migration NNNN_x changed after it was applied` | someone edited a merged migration | revert the edit and add a new migration with the change |
| `take the migration lock: ... deadline exceeded` | another run held the lock for the whole 5-minute run limit | find it: `SELECT pid, state, query_start, query FROM pg_stat_activity WHERE application_name = 'rarebit-validator-migrate';` If it's a stuck run, end it with `SELECT pg_terminate_backend(<pid>);` (state-changing), then rerun the Job |
| `lock timeout` during a migration | the DDL waited 5 s for a table lock held by a long transaction | rerun the Job when the long transaction ends; find it in `pg_stat_activity` (`xact_start`) |
| `the database doesn't accept connections yet; trying again` (WARN), repeated | normal while Postgres starts: `migrate` waits up to `VALIDATOR_MIGRATE_DB_WAIT` (10 min) for it, without failing the Job's pod | none while Postgres is coming up; if it lasts, as for "not ready" above |
| `the database didn't accept connections within 10m0s: failed to connect ...` | Postgres didn't come up within the wait | as for "not ready" above, then rerun the Job |
| `failed to connect ...` with `password authentication failed` or `database "…" does not exist` | the wrong credentials or database name: `migrate` doesn't wait for these, since waiting won't fix them | fix the Secret that `DATABASE_URL` comes from, then rerun the Job |
| `a role migrate grants doesn't exist yet; trying again` (WARN, with the role), repeated | normal on a new cluster: CloudNativePG creates the roles `validator` and `ingest` (its managed roles) a little after the database accepts connections, and `migrate` waits up to 2 minutes for it (ADR 0155) | none while the cluster comes up |
| `the role "validator" doesn't exist after 2m0s` (or `"ingest"`) | the operator didn't create the role: it isn't in the Cluster's `spec.managed.roles`, or the operator couldn't reconcile it | `kubectl -n <namespace> get cluster rarebit-pg -o jsonpath='{.status.managedRolesStatus}'` names the role and the error; fix `deploy/platform/postgres` (or `deploy/preview`) in a PR, then rerun the Job |
| `grant the reader role: the reader role "validator" can still write …` | the role can do more than grants can take back: it has an attribute besides LOGIN (superuser, say), it's a member of any role (the owner or `pg_write_all_data`, even without INHERIT: `SET ROLE` still works), or a write was granted to `PUBLIC`. The line names which. `migrate` stopped before loading anything | find who changed it: `SELECT rolsuper, (SELECT array_agg(b.rolname) FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.roleid WHERE m.member = r.oid) FROM pg_roles r WHERE rolname = 'validator';`. The managed role puts its own attributes back; a membership granted by hand goes with `REVOKE <role> FROM validator;` (state-changing). Then rerun the Job |
| `grant the reader role: the reader role "validator" is the role migrate connects as` | `VALIDATOR_READER_ROLE` names the owner, or both Jobs got the same Secret | the Job's `DATABASE_URL` is `rarebit-pg-app`, the validator's is `rarebit-pg-validator` (`deploy/envs/<env>/validator*/values.yaml`); `make deploy` checks it |
| `grant the ingest role: ERROR: the writer role ingest …` | the role ingest connects as could do more than add answers: an attribute besides LOGIN, a membership, another privilege on a table, view or sequence migrate owns (granted by hand, or to `PUBLIC`), `EXECUTE` on another function migrate owns (a new function is every role's to call until its migration revokes it from `PUBLIC`), or `CREATE` in the database or a schema; or it is migrate's own role (ADR 0177) | the message names which; take it back by hand as the owner (`REVOKE …`), or add the missing `REVOKE … FROM PUBLIC` to the migration that made the function, or fix `deploy/platform/postgres` if the role's attributes come from there, then rerun the Job. Ingest's pods stay unready meanwhile and the answers wait in the stream |

**Rotating the read-only role's password** (every step but the hashes changes state, rule 2). Argo CD caches each commit's rendered manifests, the random password included, so a Secret deleted while main hasn't moved comes back with the same password unless the render is refreshed first:
1. Refresh the render: `kubectl -n argocd annotate application postgres argocd.argoproj.io/refresh=hard --overwrite` (a preview: its `pr-<n>-base` Application).
2. Note the password's hash, never the value: `kubectl -n rarebit get secret rarebit-pg-validator -o jsonpath='{.data.password}' | sha256sum`.
3. Delete the Secret (`kubectl -n rarebit delete secret rarebit-pg-validator`). Argo CD makes it again from the new render, and CloudNativePG sets its password on the role. Take the hash again: if it's the same, the old render was used, so go back to step 1.
4. Restart the validator (`kubectl -n rarebit rollout restart deployment validator`): it reads `DATABASE_URL` only at start, so until then new connections fail while open ones keep working. Note the time.
5. Once the new pods are ready, end the sessions opened before the restart, which a leaked password may hold: `SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE usename = 'validator' AND backend_start < '<the restart time>';`, as `postgres` on the primary.
| `typo search cut at the candidate limit: entries after it can't match` (WARN, with `use`, `category`, `letter`, `limit`), and `validator_fuzzy_candidates_truncated_total{use="match"\|"suggest"}` rising | the entries of that category and first letter within one letter of the answer's length (`match`) or two (`suggest`) are more than `VALIDATOR_FUZZY_CANDIDATES`, so only the first ones alphabetically were compared: a typo of a later entry was reported `unknown` (it went to the room vote) or got no "did you mean …?". The word-list check keeps every letter of a category within the default (500), so with the default this means the deployed value is lower | compare the deployed `VALIDATOR_FUZZY_CANDIDATES` with `limit` in the log and with the words under that letter (`python data/tools/check_data.py --coverage`). A lowered value: put the default back (a PR to the values). Otherwise split the category into narrower ones, or raise the default in `apps/validator/internal/config/config.go` and rarebit-cli's `kFuzzyCandidates` together (a validator deploy). Nothing is lost meanwhile: votes settle the answers |

Rerunning the migrate Job is always safe: applied migrations are skipped, and a content load does nothing when the latest load had the same files and wrote this image's key set.

**State-changing commands:**
- deleting and recreating a Job (`kubectl delete job <migrate-job>`, then a resync);
- deleting the Secret `rarebit-pg-validator`, and restarting the validator;
- `pg_terminate_backend`, and `REVOKE`;
- changing a secret in SSM.

In a shared environment a human runs them or approves the exact command (CLAUDE.md → Rules, rule 2); in your own preview namespace you may run them yourself.

## Verify

- `curl -s <pod or service>/readyz` → `{"status":"ready"}`;
- a sample answer: `curl -s -X POST <service>/v1/validate -d '{"category":"country","letter":"י","answer":"ישראל"}'` → `"result":"valid"`;
- a refused word (ADR 0194): `curl -s -X POST <service>/v1/validate -d '{"category":"food","letter":"ת","answer":"תפוח"}'` → `"result":"invalid","reason":"refused"`. `unknown` or `valid` there means the pod runs an image from before the refusal, or the last load came from one: `SELECT id, refuses FROM categories WHERE refuses <> '{}';` lists what the database refuses (`food` and `dessert`, both `plant`);
- the playable categories: `curl -s <service>/v1/categories` → a non-empty `categories` list;
- the public counts: `curl -s https://tiktakot.app/answer-counts.json` → `"database"` and `"months"`, and `/voted-words.json` there → `"words"`; while `/v1/categories` and `/metrics` there get the web UI's own answer (a redirect, a 404), never the validator's;
- the bots' words: `curl -s -X POST <service>/v1/words -d '{"category":"country","letter":"י","count":3}'` → up to 3 words in `words`;
- the migrate Job log ends with `"msg":"migrate done"` with `"reader_role":"validator"` and `"ingest_role":"ingest"`, and a rerun shows `"migrations_applied":0,"content_changed":false`;
- each validator pod logs `"msg":"database pool"` with `"db_user":"validator"`: it reads as the read-only role (ADR 0155);
- after a content load, each pod's `/metrics` shows the new counts within a readiness period: `validator_words_loaded{category="…"}` per live category, the same value on every pod once the rollout ends. No series at all means no readiness check has succeeded since the pod started.

## Roll back or escalate

- **A bad content load:** revert the data PR; the next migrate run loads the previous files. A category removed by mistake comes back when its file does (retired categories keep their row).
- **A bad migration:** migrations go forward only. Roll the image back (the old code must work with the new schema), then fix it with a new migration.
- **Postgres itself down:** follow the database's runbook. The validator recovers by itself within a couple of seconds of Postgres answering: connection attempts and dials time out after 2 s, and readiness uses a connection of its own.

## Prevention

- `make check` runs the word-list check on every data change, before the loader ever sees it. It also refuses a category with more words under one first letter than the typo search reads (the default of `VALIDATOR_FUZZY_CANDIDATES`), so no list can grow past the search unnoticed.
- The migrate Job will run before each rollout (ADR 0014, a follow-up with the chart), so new pods never start against an unmigrated schema; readiness also refuses a schema older than the image.
- The alerts above, each linked to its section (ADR 0100).
