#!/usr/bin/env bash
# Smoke test for the ingest image, run the way Kubernetes runs it: non-root, read-only root filesystem,
# no capabilities. Checks the image contract (apps/ingest/Dockerfile), the runtime endpoints, the JSON
# logs, a bad setting refused at start, and the drain on SIGTERM. Made by plat new-service (ADR 0102).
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

# A bad setting stops it at start, named in a JSON log line.
if out="$(docker run --rm "${hardened[@]}" -e DRAIN_DELAY=soon "$image" 2>&1)"; then
  fail "it started with DRAIN_DELAY=soon"
fi
grep -q '"msg":"invalid configuration".*DRAIN_DELAY' <<<"$out" || fail "no JSON error naming DRAIN_DELAY: $out"
pass "a bad setting is refused at start, with the reason in a JSON log line"

# Serving: the runtime endpoints on a published port, as the kubelet and Prometheus reach them.
docker run -d --name "${id}-serve" "${hardened[@]}" -e DRAIN_DELAY=3s -p 127.0.0.1::8080 "$image" >/dev/null
port="$(docker port "${id}-serve" 8080/tcp | head -n1 | sed 's/.*://')"
base="http://127.0.0.1:$port"
for _ in $(seq 50); do
  curl -fsS -o /dev/null "$base/readyz" 2>/dev/null && break
  sleep 0.2
done
code() { curl -s -o /dev/null -w '%{http_code}' --max-time 2 "$base$1" || true; }
[ "$(code /readyz)" = 200 ] || fail "/readyz didn't answer 200: $(docker logs "${id}-serve" 2>&1 | tail -n 5)"
[ "$(code /healthz)" = 200 ] || fail "/healthz didn't answer 200"
[ "$(code /v1/ping)" = 200 ] || fail "/v1/ping didn't answer 200"
curl -fsS "$base/version" | grep -q "\"version\":\"$version\"" || fail "/version doesn't report $version"
curl -fsS "$base/metrics" | grep -q '^ingest_http_requests_total{code="200",method="get",route="/v1/ping"} 1$' ||
  fail "/metrics has no request counter for /v1/ping"
pass "/readyz, /healthz, /v1/ping, /version and /metrics answer"
docker logs "${id}-serve" 2>/dev/null | head -n1 | grep -q '^{.*"msg":"listening"' || fail "the first log line isn't JSON"
pass "logs are JSON on stdout"

# The stop: SIGTERM makes /readyz fail while it still serves, then it exits 0 after the drain.
docker kill -s TERM "${id}-serve" >/dev/null
sleep 1
[ "$(code /readyz)" = 503 ] || fail "/readyz isn't 503 while draining"
[ "$(code /v1/ping)" = 200 ] || fail "it stopped serving before the drain delay"
pass "on SIGTERM: /readyz 503, still serving"
exit_code="$(docker wait "${id}-serve")"
[ "$exit_code" = 0 ] || fail "it exited $exit_code after SIGTERM, not 0"
docker logs "${id}-serve" 2>/dev/null | grep -q '"msg":"stopped"' || fail "no \"stopped\" log line"
pass "exits 0 after the drain"
echo "image smoke test passed: $image"
