#!/usr/bin/env bash
# Smoke test for the ingest image, run the way Kubernetes runs it: non-root, read-only root filesystem,
# no capabilities. Checks the image contract (apps/ingest/Dockerfile), the runtime endpoints while Redis and
# Postgres can't be reached, the JSON logs, a bad setting refused at start, no password in any log line, and
# the drain on SIGTERM. Made by plat new-service (ADR 0102); make ingest-integration covers the consuming.
#
#   bash image-smoke.sh <image>      (make ingest-image-smoke)
#
# Needs Docker and curl. Leaves no containers behind.
set -euo pipefail

image="${1:?usage: bash image-smoke.sh <image>}"
max_mb="${MAX_IMAGE_MB:-30}" # unpacked
id="rarebit-smoke-ingest-$$"
hardened=(--read-only --cap-drop ALL --security-opt no-new-privileges)

cleanup() { docker rm -fv "${id}-files" "${id}-serve" >/dev/null 2>&1 || true; }
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}
pass() { echo "ok    $*"; }

# The image itself.
user="$(docker image inspect -f '{{.Config.User}}' "$image")"
[[ "$user" =~ ^[1-9][0-9]*(:[0-9]+)?$ ]] ||
  fail "the image's user must be a numeric non-root uid (runAsNonRoot can't check a name): \"$user\""
pass "runs as user $user"
# The file listing, from an export: the same on every Docker storage backend.
docker create --name "${id}-files" "$image" >/dev/null
listing="$(docker export "${id}-files" | tar -tv)"
docker rm -v "${id}-files" >/dev/null
size_mb="$(awk '{s += $3} END {printf "%d", s / 1000000}' <<<"$listing")"
[ "$size_mb" -le "$max_mb" ] || fail "the image is $size_mb MB unpacked, over the $max_mb MB limit"
pass "$size_mb MB unpacked (limit $max_mb MB)"
writable="$(awk '$1 ~ /^-.......w/ {print $NF}' <<<"$listing")"
[ -z "$writable" ] || fail "world-writable files: $writable"
privileged="$(awk '$1 ~ /^-..[sS]/ || $1 ~ /^-.....[sS]/ {print $NF}' <<<"$listing")"
[ -z "$privileged" ] || fail "setuid or setgid files: $privileged"
pass "no world-writable, setuid or setgid files"
if docker run --rm --entrypoint sh "$image" -c true >/dev/null 2>&1; then
  fail "the image has a shell"
fi
pass "no shell"
version="$(docker run --rm "${hardened[@]}" "$image" version)"
revision="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image")"
case "$version" in
  "" | unknown) fail "version printed \"$version\": is GIT_SHA wired to -X main.version?" ;;
esac
[ "$version" = "$revision" ] || fail "version $version doesn't match the image's revision label \"$revision\""
pass "version $version, the same as the revision label"

# Its dependencies, as URLs it can't reach (port 1 inside the container): the image is checked alone. Each URL
# holds a password that must never show up in a log line or an answer.
secret="smoke-$$-not-a-password"
deps=(-e "REDIS_URL=redis://:$secret@127.0.0.1:1/0" -e "DATABASE_URL=postgres://ingest:$secret@127.0.0.1:1/app")

# A bad setting stops it at start, named in a JSON log line; so does a missing one.
seen="" # every log line and answer so far, scanned for the password at the end
if out="$(docker run --rm "${hardened[@]}" "${deps[@]}" -e DRAIN_DELAY=soon "$image" 2>&1)"; then
  fail "it started with DRAIN_DELAY=soon"
fi
seen+="$out"
grep -q '"msg":"invalid configuration".*DRAIN_DELAY' <<<"$out" || fail "no JSON error naming DRAIN_DELAY: $out"
if out="$(docker run --rm "${hardened[@]}" -e "DATABASE_URL=postgres://ingest:$secret@127.0.0.1:1/app" "$image" 2>&1)"; then
  fail "it started without REDIS_URL"
fi
seen+="$out"
grep -q '"msg":"invalid configuration".*REDIS_URL is required' <<<"$out" || fail "no JSON error naming REDIS_URL: $out"
pass "a bad or missing setting is refused at start, with the reason in a JSON log line"

# Serving: the runtime endpoints on a published port, as the kubelet and Prometheus reach them.
docker run -d --name "${id}-serve" "${hardened[@]}" "${deps[@]}" -e DRAIN_DELAY=3s -p 127.0.0.1::8080 "$image" >/dev/null
port="$(docker port "${id}-serve" 8080/tcp | head -n1 | sed 's/.*://')"
base="http://127.0.0.1:$port"
for _ in $(seq 50); do
  curl -fsS -o /dev/null "$base/healthz" 2>/dev/null && break
  sleep 0.2
done
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 3 "$base$1" || true; }
[ "$(code /healthz)" = 200 ] || fail "/healthz didn't answer 200: $(docker logs "${id}-serve" 2>&1 | tail -n 5)"
ready="$(curl -s --max-time 3 "$base/readyz" || true)"
grep -q '"failed":\["redis","postgres","consumer"\]' <<<"$ready" ||
  fail "/readyz doesn't name both dependencies, and the consumer that can't start, as down: $ready"
[ "$(code /readyz)" = 503 ] || fail "/readyz isn't 503 with its dependencies down"
pass "/healthz 200 and /readyz 503 naming redis, postgres and the consumer, while neither can be reached"
curl -fsS "$base/version" | grep -q "\"version\":\"$version\"" || fail "/version doesn't report $version"
metrics="$(curl -fsS "$base/metrics")"
grep -q '^ingest_http_requests_total{code="503",method="get",route="/readyz"} [1-9]' <<<"$metrics" ||
  fail "/metrics has no request counter for /readyz"
for series in 'ingest_entries_total{result="stored"} 0' 'ingest_errors_total{op="group"} [1-9]' 'ingest_stream_lag_entries 0'; do
  grep -q "^$series" <<<"$metrics" || fail "/metrics has no $series"
done
pass "/version and /metrics answer; the consumer counts its failed calls to Redis"
docker logs "${id}-serve" 2>/dev/null | head -n1 | grep -q '^{.*"msg":"listening"' || fail "the first log line isn't JSON"
pass "logs are JSON on stdout"

# The stop: SIGTERM makes /readyz fail while it still serves, then it exits 0 after the drain.
docker kill -s TERM "${id}-serve" >/dev/null
sleep 1
curl -s --max-time 3 "$base/readyz" | grep -q '"status":"draining"' || fail "/readyz doesn't say draining"
[ "$(code /healthz)" = 200 ] || fail "it stopped serving before the drain delay"
pass "on SIGTERM: /readyz 503 draining, still serving"
exit_code="$(docker wait "${id}-serve")"
[ "$exit_code" = 0 ] || fail "it exited $exit_code after SIGTERM, not 0"
logs="$(docker logs "${id}-serve" 2>&1)"
grep -q '"msg":"stopped"' <<<"$logs" || fail "no \"stopped\" log line"
pass "exits 0 after the drain"
if grep -q -- "$secret" <<<"$seen$logs$ready$metrics"; then
  fail "a URL's password shows up in a log line or an answer"
fi
pass "no password in any log line or answer"
echo "image smoke test passed: $image"
