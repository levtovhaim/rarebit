# Security and policy

Who can change what, and what stops them.

![CI, runners and agents, end to end](../diagrams/ci-end-to-end.svg)

## What it is

- **The server:** only TCP 22, 80 and 443 answer from the internet. An nftables fence drops the rest before Kubernetes can open a port of its own, and the Kubernetes API is reached through SSH ([ADR 0187](../adr/0187-an-always-on-environment-on-one-rented-server.md)). Players come in over HTTPS, with a Let's Encrypt certificate.
- **No static cloud keys:** CI pushes images with the job's own GitHub token. For AWS, while it's switched on, it gets a short-lived role through GitHub OIDC. There is one role per kind of job, and each trusts one exact subject and audience.
- **No secrets in git:** on the server, `server.sh` makes the passwords and a person types the alerts' addresses, and k3s encrypts them in its datastore. On AWS they're in SSM Parameter Store, and External Secrets copies them into the cluster.
- **Supply chain:** actions are pinned by commit, images by digest, and tools by version. Dependency updates wait 7 days, except security fixes. Images are scanned before they're pushed ([ADR 0061](../adr/0061-ci-builds-scans-and-pushes-the-images.md)). The upstream Redis comes from ECR Public's mirror of the official images, not Docker Hub, and loads none of its bundled modules ([ADR 0153](../adr/0153-docker-official-images-from-ecr-public.md)).
- **The database:** the validator answers players as a Postgres role that can only read; only its `migrate` Job connects as the tables' owner, and grants that role `SELECT`. CloudNativePG makes the role, and its password is random, made once by the chart and never in git or SSM ([ADR 0155](../adr/0155-the-validator-reads-as-its-own-read-only-role.md)). The ingest worker connects as a role that may only add answers and keep their partitions, granted the same way; the rows it adds name no room, player or address ([ADR 0168](../adr/0168-ingest-stores-one-row-per-answer-without-room-or-player.md)).
- **In the cluster:** services run non-root with a read-only root filesystem. [Six Kyverno policies](../../platform/policies/) check the golden path, one of them any new binding to `cluster-admin`, in every namespace. Two of them refuse a pod in the app namespace: an image by tag, or from outside our registries; the others report ([ADR 0162](../adr/0162-the-image-rules-enforce-and-fail-closed.md)). Kyverno's own pods may connect only to kube-dns, and to private addresses on the Kubernetes API's ports. Native admission policies refuse writes: one fences previews, one KEDA's operator, one the global parameters' readers, one the ALB's Ingresses outside the app namespace.
- **The game in public:** each client address has a limit on connection attempts, seats and rooms, counted in Redis so every game pod shares it. Redis refuses writes when full rather than drop a game ([ADR 0130](../adr/0130-per-address-limits-in-redis-and-a-redis-that-refuses-writes-when-full.md)). The Ingress sends the game only its Socket.IO path, so its `/metrics` and probes stay private. In quick play, a room's vote counts one vote per client address and none from the address of the answer's author, so extra tabs can't decide it; the room keeps a salted hash of each seat's address, never the address ([ADR 0144](../adr/0144-quick-play-votes-count-once-per-address.md)).
- **People and agents:** a command that changes infrastructure needs a person's decision ([ADR 0007](../adr/0007-infra-changes-by-human-approval.md)); the nightly teardown is the one that runs unattended. Agents run by `plat agents run` get no GitHub credential.

## Why

| Choice | Reason | ADR |
|---|---|---|
| A fence in front of Kubernetes on the server | a host firewall never sees a port that Kubernetes opens | [0187](../adr/0187-an-always-on-environment-on-one-rented-server.md) |
| One OIDC role per kind of job | a pull request job can't take main's rights | [0038](../adr/0038-github-oidc-roles.md) |
| Images are public, and run only by digest | no cluster holds a pull credential; a tag that moves changes nothing that runs | [0185](../adr/0185-images-are-public-packages-on-githubs-container-registry.md) |
| Official images from ECR Public, Redis without modules | no Docker Hub limit shared through the NAT instance's one address on the game's path, and Redis runs only the code the game calls | [0153](../adr/0153-docker-official-images-from-ecr-public.md) |
| Account ID out of git, private state units | the repository and its CI logs are public | [0035](../adr/0035-account-id-out-of-git.md), [0042](../adr/0042-private-state-units.md) |
| Write-only secrets in SSM | no value in git, a plan or Terraform state | [0071](../adr/0071-secrets-from-ssm-through-external-secrets.md) |
| No Actions cache | one job could poison what other runs restore, and a vendor's runner could do it whatever the workflow says | [0044](../adr/0044-ci-tools-from-mise-without-its-env.md) |
| Tools only from `mise.lock` | a release file replaced after it was locked fails the install instead of running in CI | [0164](../adr/0164-ci-installs-tools-only-from-mise-lock.md) |
| The validator reads as a read-only role | a bug or an injection in the code that serves players can't change or drop the word lists | [0155](../adr/0155-the-validator-reads-as-its-own-read-only-role.md) |
| Ingest adds answers through an insert-only role, as rows with no room, player or address | a bug in it can't read, change or delete the answers, and a row names no player or game, only a hash that its players could compute | [0168](../adr/0168-ingest-stores-one-row-per-answer-without-room-or-player.md), [0177](../adr/0177-migrate-owns-the-answers-table-and-ingest-writes-through-an-insert-only-role.md) |
| Kyverno audits first | a rule proves itself before it blocks | [0054](../adr/0054-policies-as-code-with-kyverno-audit-first.md) |
| The image rules enforce, and fail closed | a pod by tag or from another registry is refused even when it bypasses git, and a Kyverno outage can't skip the check; three replicas keep that outage rare (one on the server, which has one node) | [0162](../adr/0162-the-image-rules-enforce-and-fail-closed.md) |
| PolicyExceptions only from Kyverno's namespace, the image rules on `kubectl debug` | an exception written elsewhere can't hide a pod from the reports, and an ephemeral container's image is checked at admission like any other | [0165](../adr/0165-policy-exceptions-from-kyvernos-namespace-and-the-image-rules-on-kubectl-debug.md) |
| The ALB takes Ingresses only from the app namespace | an Ingress in any other namespace can't join the shared load balancer and take a host or a path from the game | [0175](../adr/0175-the-alb-belongs-to-the-app-namespace.md) |
| No binding to `cluster-admin` but the platform's own | one binding would outrank every other guard; `make deploy` covers the namespaces Kyverno doesn't see | [0157](../adr/0157-no-binding-to-cluster-admin.md) |
| Native admission fences | a hard boundary, with no webhook to fail open | [0086](../adr/0086-a-native-admission-fence-for-previews.md), [0105](../adr/0105-keda-operator-fenced-by-a-native-admission-policy.md), [0175](../adr/0175-the-alb-belongs-to-the-app-namespace.md) |
| NetworkPolicies enforced in prod | what kind enforces, prod enforces too | [0108](../adr/0108-prod-enforces-networkpolicies-with-the-vpc-cni.md) |
| The app namespace denies all but its own paths, each allowed at both ends | a pod of a preview, another add-on or the namespace itself can't reach Redis, Postgres or the validator, and a pod taken over can't reach the internet; `make deploy` tries every path, allowed and refused | [0174](../adr/0174-the-app-namespace-denies-all-but-its-paths.md) |
| A scoped teardown role | an unattended job can't remove the account's other roles or anything untagged, and in the cluster it can't read the app's Secrets or exec into a pod | [0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md), [0151](../adr/0151-teardown-role-needs-the-tag-and-gets-only-its-cleanup-rbac.md) |
| Per-address limits in Redis, fixed windows | one script can't fill Redis with rooms, whichever pod it reaches, and an address costs one small key per limit | [0130](../adr/0130-per-address-limits-in-redis-and-a-redis-that-refuses-writes-when-full.md) |
| Agents without a credential, sandboxed | an agent's work reaches GitHub only through checks | [0090](../adr/0090-agents-hold-no-github-credential.md), [0091](../adr/0091-agents-run-under-an-allowlist-and-an-os-sandbox.md), [0115](../adr/0115-the-agents-sandbox-reopens-only-the-pinned-tools.md) |

## How it fails

| Failure | What happens | Runbook |
|---|---|---|
| CI can't assume its role | the push or plan step fails; running environments aren't affected | [CI and AWS: what it means](../runbooks/github-oidc.md#what-it-means) |
| A pod in the app's namespace breaks a golden-path policy | it's admitted, reported and alerted on; an image by tag or from another registry is refused instead | [policy violations](../runbooks/policy-violations.md#policyviolation) |
| Kyverno's admission controller is down: all three replicas, or the server's one | no new or changed pod in the app namespace until one answers, nor a write of a Deployment, Job or other pod controller there; running pods keep running, and every other namespace is untouched | [policy violations: Kyverno is down](../runbooks/policy-violations.md#kyverno-is-down) |
| The validator's role is missing, can write, or has the wrong password | migrate stops before the rollout, or the new pods stay unready while the old ones serve | [validator: diagnose](../runbooks/validator.md#diagnose-first-5-minutes) |
| A service calls something no path in the app namespace allows | the connection is refused on the server, and times out on kind and in prod; the caller's own alert fires; `make deploy` fails first when the call is in its settings | [network policies](../runbooks/network-policies.md#diagnose-first-5-minutes) |
| Ingest's role is missing, can do more, or has the wrong password | migrate stops, or ingest stays unready and the answers wait in the stream | [ingest: fix](../runbooks/ingest.md#fix) |
| A preview's chart writes outside its preview | the sync is refused | [previews: diagnose](../runbooks/previews.md#diagnose-first-5-minutes) |
| KEDA's operator writes what it shouldn't | the write is refused | [autoscaling: fix](../runbooks/autoscaling.md#fix) |
| The teardown is denied a call (`AccessDenied` in AWS, `Forbidden` in the cluster) | prod stays partly up | [eks: roll back or escalate](../runbooks/eks.md#roll-back-or-escalate) |
| One address opens rooms or takes seats past its limit | it's refused, and a warning fires after 10 minutes | [game: GameAddressLimited](../runbooks/game.md#gameaddresslimited) |
| Redis fills up | it refuses writes: no room starts or moves on until keys expire, and a warning fires at 70 % | [game: GameRedisMemoryHigh](../runbooks/game.md#gameredismemoryhigh) |
| ECR Public can't serve Redis's image | a Redis pod that must start waits in `ImagePullBackOff` and the game goes unready; running pods keep running | [ecr: Redis's image from ECR Public](../runbooks/ecr.md#rediss-image-from-ecr-public) |
| A webhook URL or the agents' key leaks | replace it, or suspend the App | [alerts: fix](../runbooks/alerts.md#fix), [agents: fix](../runbooks/agents.md#fix) |

## Limits

- Two of Kyverno's policies enforce, the image rules; the others still audit (#82). The registry rule reads the tag, not who built the digest, and accepts kind's registry in every environment (#433).
- The person with the server's SSH key has the whole cluster, and Traefik, which faces the internet, can read every Secret in the app namespace ([ADR 0187](../adr/0187-an-always-on-environment-on-one-rented-server.md)).
- The app namespace's NetworkPolicies are proven on kind, and in prod on AWS only at the next `up`; Postgres may open HTTPS to any public address, for S3 ([ADR 0174](../adr/0174-the-app-namespace-denies-all-but-its-paths.md)).
- Grafana's images (Grafana, Loki, Alloy) still come from Docker Hub without an account, through one address: the server's, or the NAT instance's on AWS (#72).
- A required approval isn't enforced on `main` yet: it asks for a pull request and a green `ci-ok`. So the agents' App token could merge a green pull request ([ADR 0090](../adr/0090-agents-hold-no-github-credential.md)).
- The teardown role can still remove two kinds of untagged resource in its region: network interfaces, and its own cluster's Pod Identity associations. In the cluster it can patch any PersistentVolume and any ScaledObject in `rarebit`, for the two changes `env.sh down` makes to them, but read no Secret ([ADR 0151](../adr/0151-teardown-role-needs-the-tag-and-gets-only-its-cleanup-rbac.md)).
- Prod on AWS, when it's up, answers over plain HTTP at its load balancer's address: the domain belongs to the server ([ADR 0186](../adr/0186-aws-on-demand-at-zero-when-off.md), [eks](../runbooks/eks.md#verify)).
- The game's limits are per address: many addresses at once (a botnet) meet only Redis's cap; there's no WAF ([ADR 0130](../adr/0130-per-address-limits-in-redis-and-a-redis-that-refuses-writes-when-full.md)).
- Some of the agents' sandbox controls haven't been tried in a live session ([agents runbook](../runbooks/agents.md)).

## Proof

- **Trust conditions:** seven wrong variants each failed the module's tests ([CI and AWS](../runbooks/github-oidc.md)).
- **What the plan role can't read:** IAM's policy simulator showed it refused contact, payment and invoice data, among others ([CI and AWS](../runbooks/github-oidc.md)).
- **Teardown role:** the calls of a real teardown, replayed in the simulator, were allowed; the same calls on another environment's or an untagged resource were denied ([ADR 0109](../adr/0109-teardown-role-scoped-by-name-in-iam-and-by-tag-for-the-network.md)). Its narrower policy and cluster rights ([ADR 0151](../adr/0151-teardown-role-needs-the-tag-and-gets-only-its-cleanup-rbac.md)) are checked by the module's tests and `make deploy`. Replayed in the simulator, the last green run's calls are all allowed when tagged `Env=prod`, and untagged only within its two exceptions (45 of 75 passed untagged before). A live run is still to come.
- **NetworkPolicy on kind:** Alertmanager's refused a game pod and admitted Grafana ([alerts runbook](../runbooks/alerts.md)). In prod, the runbook checks it after each `up` ([eks: verify](../runbooks/eks.md#verify)).
- **The image rules on kind, 2026-12-12:** a `make kind-up` from zero with both denying ended Synced and Healthy, with 0 failures in the reports. Server-side dry runs in `rarebit` refused a pod by tag and one from Docker Hub, admitted one by digest from our registry, and admitted the refused two in `default`. The refusals fired `PolicyViolation`. Under a saturated host, two of the three admission replicas restarted, one at a time; the third kept answering ([ADR 0162](../adr/0162-the-image-rules-enforce-and-fail-closed.md)).
- **The read-only role:** the integration tests connect as it and read all the validator serves, while each write (insert, update, delete, truncate, create, alter, drop) is refused; migrate refuses a role that can do more than read: the owner, a member of it (even without INHERIT), `pg_write_all_data`, a superuser, a role with CREATEDB, or a column write granted to every role ([ADR 0155](../adr/0155-the-validator-reads-as-its-own-read-only-role.md)).
- **The insert-only role:** the validator's integration tests connect as ingest's role after migrate has granted it. It inserts each answer once and calls the partitions' upkeep. Reading, changing, deleting or truncating rows, touching a partition, making a table and reading the word lists are each refused. Migrate refuses the owner, a member of another role, a superuser, a role with CREATEROLE, and a read granted to every role ([ADR 0177](../adr/0177-migrate-owns-the-answers-table-and-ingest-writes-through-an-insert-only-role.md)).
- **Per-address limits:** the integration tests, on two game pods sharing one Redis, refuse an address past each limit on both pods and admit it again after the window ([ADR 0130](../adr/0130-per-address-limits-in-redis-and-a-redis-that-refuses-writes-when-full.md)).
- **Agents, live on 2026-12-02:** the off switch stopped a running session in 17 seconds. Fetching a page, reading the machine's cloud config, `curl` and `git push` were denied. A commit to protected paths wasn't published ([agents runbook](../runbooks/agents.md)).
