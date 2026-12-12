# ingest

Reads the game's scored answers from the Redis stream and stores them in Postgres, anonymous, for the rarity job.

Made by `plat new-service` (ADR 0102): a Go HTTP service on the golden path, with the runtime contract in place (CLAUDE.md rule 7). `GET /v1/ping` is the example route; replace it with the service's own, and this paragraph with what it does.

## Run it

```bash
make ingest                  # go vet, go test -race, go build into build/
make ingest-image-smoke      # the image, run non-root and read-only: its contract, endpoints and drain
cd apps/ingest && go run .   # serves on :8080
```

## Settings

Environment variables, checked at start: a bad value stops the process with every problem named in one JSON log line.

| Variable | Default | Meaning |
|---|---|---|
| `ADDR` | `:8080` | Where it listens, `host:port` or `:port` |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn` or `error` |
| `DRAIN_DELAY` | `5s` | On SIGTERM, how long `/readyz` fails while it still serves (0 to 1m) |
| `SHUTDOWN_TIMEOUT` | `20s` | Then how long the requests in flight get (1s to 5m) |
| `GOMEMLIMIT` | (Go's) | Go's heap target; the deployment sets it below the memory limit |

## Endpoints

| Path | Answer |
|---|---|
| `GET /v1/ping` | `{"service":"ingest","status":"pong"}` (the example route) |
| `GET /healthz` | 200 while the process answers (liveness: never a dependency's check) |
| `GET /readyz` | 200 when ready, 503 while draining (readiness: add a check of each dependency it needs to serve) |
| `GET /version` | the git SHA it was built from |
| `GET /metrics` | Prometheus: `ingest_http_requests_total`, `ingest_http_request_duration_seconds`, `ingest_draining`, `ingest_build_info`, and Go's and the process's |

## Deploy

The shared chart (`deploy/charts/service`) runs it with `deploy/apps/ingest/values.yaml`, each environment's layer in `deploy/envs/<env>/ingest/`, and prod's image pin, which CI's promotion writes (ADR 0084). Argo CD deploys it to every environment from git (ADR 0051), and a preview runs it too (ADR 0081).

### Settings the deployment must get right

- **The grace period** outlasts the preStop pause + `DRAIN_DELAY` + `SHUTDOWN_TIMEOUT` + 3 s, or the kubelet kills requests still in flight. `make deploy` checks it.
- **A preStop pause or `DRAIN_DELAY`, not both:** either keeps the pod serving while the Service drops it.
- **The memory limit** sits above `GOMEMLIMIT`, so Go collects garbage before the kernel kills the container.
- **Read-only root filesystem, non-root:** the image needs neither a writable disk nor a shell.
