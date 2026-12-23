#!/usr/bin/env bash
# Tests for what keeps a service from running unscraped or unscaled on a new cluster (ADR 0183), run by make
# deploy: deploy/wait-add-on-kinds.sh with kubectl and sleep replaced by stubs, and the two up scripts that call
# it. Nothing here reaches a cluster. What the list names is checked against the chart in render.sh.
set -uo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
assert() { # assert <what> <command...>
  local what=$1
  shift
  if "$@" >/dev/null 2>&1; then pass=$((pass + 1)); else
    fail=$((fail + 1))
    printf 'FAIL: %s\n' "$what" >&2
  fi
}

mkdir "$tmp/bin"
# kubectl: logs its arguments, and has the objects $tmp/have lists ("<kind> <name>" lines). It answers what's in
# $tmp/error instead, when there's something, and fails. Each sleep is one round of the wait: it adds the next line of
# $tmp/later, if any, and clears $tmp/error when $tmp/recovers exists.
cat >"$tmp/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_DIR/log"
[ ! -s "$STUB_DIR/error" ] || { cat "$STUB_DIR/error" >&2; exit 1; }
grep -qxF "$6 $7" "$STUB_DIR/have" && { echo "$6/$7"; exit 0; }
echo "Error from server (NotFound): $6 \"$7\" not found" >&2
exit 1
STUB
cat >"$tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >>"$STUB_DIR/log"
[ ! -e "$STUB_DIR/recovers" ] || : >"$STUB_DIR/error"
[ -s "$STUB_DIR/later" ] || exit 0
head -n1 "$STUB_DIR/later" >>"$STUB_DIR/have"
sed -i 1d "$STUB_DIR/later"
STUB
chmod +x "$tmp/bin/kubectl" "$tmp/bin/sleep"
run() { # run <arguments...>: the wait with the stubs; $out is what it printed, $rc its exit code
  : >"$tmp/log"
  out="$(STUB_DIR="$tmp" PATH="$tmp/bin:$PATH" timeout 60 bash "$root/deploy/wait-add-on-kinds.sh" "$@" 2>&1)"
  rc=$?
}

: >"$tmp/error"
# kubectl never waits on its own: every call is cut off, so the wait ends on time
# shellcheck disable=SC2016 # the script's text, not expanded
assert "every kubectl call has a time limit" \
  test "$(grep -c '[^#]*kubectl --context "$ctx"' "$root/deploy/wait-add-on-kinds.sh")" = "$(grep -c 'timeout [0-9]* kubectl --context "$ctx"' "$root/deploy/wait-add-on-kinds.sh")"
# Everything prod's values ask for, as "<kind> <service>"
wanted="$(bash "$root/ci/services.sh" add-on-kinds prod | awk '{ print $2, $1 }')"
assert "prod asks for the game's ServiceMonitor and ScaledObject" test "$(grep -c ' game$' <<<"$wanted")" = 2
assert "prod asks for nothing of Redis (not ours) or the migrate Job" bash -c "! grep -qE ' (redis|validator-migrate)\$' <<<'$wanted'"

# All there: done at once, after asking for each object in the app namespace of the context it was given
printf '%s\n' "$wanted" >"$tmp/have"
: >"$tmp/later"
run some-context prod 1
assert "all there: exits 0 (rc $rc: $out)" test "$rc" = 0
assert "all there: no wait" bash -c "! grep -q '^sleep' '$tmp/log'"
assert "all there: one read per object, none skipped" test "$(grep -c . "$tmp/log")" = "$(grep -c . <<<"$wanted")"
assert "every read is a get in the app namespace, with the context it was given" \
  bash -c "! grep -qvE '^--context some-context -n rarebit get [a-z.]+ [a-z-]+ -o name\$' '$tmp/log'"

# One late: it waits for it, then passes
grep -vx 'scaledobjects.keda.sh game' <<<"$wanted" >"$tmp/have"
echo 'scaledobjects.keda.sh game' >"$tmp/later"
run some-context prod 1
assert "one late: exits 0 (rc $rc: $out)" test "$rc" = 0
assert "one late: it waited one round, naming what it waits for" \
  bash -c "[ \$(grep -c '^sleep' '$tmp/log') = 1 ] && grep -q 'waiting for: game (scaledobjects)\$' <<<'$out'"

# Never there: it fails, names each, and gives the way out. Its exit code is this case's own: platform/server.sh up
# restarts Argo CD's controller on it
grep -vx -e 'scaledobjects.keda.sh game' -e 'servicemonitors.monitoring.coreos.com web' <<<"$wanted" >"$tmp/have"
: >"$tmp/later"
run some-context prod 0
assert "never there: exits 3 (rc $rc)" test "$rc" = 3
assert "never there: names both, and only those ($out)" grep -qF 'still missing after 0 min: game (scaledobjects), web (servicemonitors)' <<<"$out"
restart='kubectl --context some-context -n argocd rollout restart statefulset argocd-application-controller'
logs='kubectl --context some-context -n argocd logs argocd-application-controller-0 > controller.log'
assert "never there: keeps the log, then restarts, with the context" \
  test "$(grep -nF "$logs" <<<"$out" | cut -d: -f1)" -lt "$(grep -nF "$restart" <<<"$out" | cut -d: -f1)"

# The kind itself isn't there yet (its CRD isn't in): missing, like an object that isn't
echo "error: the server doesn't have a resource type \"servicemonitors\"" >"$tmp/error"
run some-context prod 0
assert "no such kind: missing (rc $rc: $out)" test "$rc" = 3 -a -n "$(grep -F 'still missing' <<<"$out")"

# A cluster it can't read says nothing about the objects: never "missing", and never the restart
for e in 'error: You must be logged in to the server (Unauthorized)' \
  'Unable to connect to the server: dial tcp 192.0.2.1:443: i/o timeout'; do
  echo "$e" >"$tmp/error"
  run some-context prod 0
  assert "can't read ($e): exits 1 (rc $rc)" test "$rc" = 1
  assert "can't read ($e): says so, with the answer ($out)" grep -qF "couldn't read the cluster after 0 min, so this says nothing about the services: $e" <<<"$out"
  # shellcheck disable=SC2016 # expanded by the inner bash
  assert "can't read ($e): nothing called missing, no restart" bash -c '! grep -qE "missing|rollout restart" <<<"$1"' _ "$out"
  assert "can't read ($e): one read per round, not one per object" test "$(grep -c '^--context' "$tmp/log")" = 1
done
# It comes back: the wait goes on and passes
printf '%s\n' "$wanted" >"$tmp/have"
touch "$tmp/recovers"
run some-context prod 1
assert "a cluster that answers again: exits 0 (rc $rc: $out)" test "$rc" = 0
rm -f "$tmp/recovers" "$tmp/error"

# An environment it doesn't know, or one without the add-ons, is an error, never a pass
run some-context nope 0
assert "an unknown environment fails, without asking the cluster (rc $rc: $out)" \
  test "$rc" = 1 -a ! -s "$tmp/log" -a -n "$(grep -F "no environment 'nope'" <<<"$out")"
run some-context preview 0
assert "an environment whose services ask for nothing fails, without asking the cluster (rc $rc: $out)" \
  test "$rc" = 1 -a ! -s "$tmp/log" -a -n "$(grep -F 'no service in preview asks' <<<"$out")"
run some-context prod ten
assert "minutes that aren't a number fail (rc $rc)" test "$rc" = 1

# Both up scripts run it, once, after Argo CD's own wait: for their own environment and context
# after <file> <line> <earlier line>: the line is there exactly once, below the earlier one
after() {
  local l e
  l="$(grep -nxF -- "$2" "$1" | cut -d: -f1)" e="$(grep -nxF -- "$3" "$1" | cut -d: -f1)"
  [[ $l =~ ^[0-9]+$ && $e =~ ^[0-9]+$ ]] && [ "$l" -gt "$e" ]
}
# shellcheck disable=SC2016 # the lines as they read in the scripts
{
  assert "env.sh up waits for prod's, after Argo CD's sync" \
    after "$root/platform/env.sh" '  bash deploy/wait-add-on-kinds.sh "$ctx" prod || exit 1' '  wait_synced 25 root "${apps[@]}"'
  assert "kind.sh up waits for kind's, after Argo CD's sync" \
    after "$root/deploy/kind/kind.sh" '  bash deploy/wait-add-on-kinds.sh "$ctx" kind || exit 1' '  wait_synced root "${apps[@]}"'
}

# Argo CD's controller: no periodic restart of its watches, and the kinds read again at least every hour. Go's
# duration format, or it falls back to its default with only a warning in the log.
setting() { NAME="$1" yq '.controller.env[] | select(.name == strenv(NAME)) | .value' "$root/deploy/argocd/values.yaml"; }
assert "Argo CD doesn't restart its watches on a timer ($(setting ARGOCD_CLUSTER_CACHE_WATCH_RESYNC_DURATION))" \
  test "$(setting ARGOCD_CLUSTER_CACHE_WATCH_RESYNC_DURATION)" = 0
assert "Argo CD reads the kinds again every hour ($(setting ARGOCD_CLUSTER_CACHE_RESYNC_DURATION))" \
  test "$(setting ARGOCD_CLUSTER_CACHE_RESYNC_DURATION)" = 1h

echo "add-on kinds tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
