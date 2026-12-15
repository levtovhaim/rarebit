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
# kubectl: logs its arguments, and has the objects $tmp/have lists ("<kind> <name>" lines). Each sleep is one round
# of the wait: it adds the next line of $tmp/later, if any.
cat >"$tmp/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_DIR/log"
grep -qxF "$6 $7" "$STUB_DIR/have" && { echo "$6/$7"; exit 0; }
echo "Error from server (NotFound): $6 \"$7\" not found" >&2
exit 1
STUB
cat >"$tmp/bin/sleep" <<'STUB'
#!/usr/bin/env bash
echo "sleep $*" >>"$STUB_DIR/log"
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

# Never there: it fails, names each, and gives the way out
grep -vx -e 'scaledobjects.keda.sh game' -e 'servicemonitors.monitoring.coreos.com web' <<<"$wanted" >"$tmp/have"
: >"$tmp/later"
run some-context prod 0
assert "never there: exits 1 (rc $rc)" test "$rc" = 1
assert "never there: names both, and only those ($out)" grep -qF 'still missing after 0 min: game (scaledobjects), web (servicemonitors)' <<<"$out"
assert "never there: prints the restart, with the context" \
  grep -qF 'kubectl --context some-context -n argocd rollout restart statefulset argocd-application-controller' <<<"$out"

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
