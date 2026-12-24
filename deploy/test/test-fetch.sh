#!/usr/bin/env bash
# Tests for deploy/test/fetch.sh, with stand-ins for helm and kubeconform that fail as often as a test asks, so
# nothing here touches the network. Part of make deploy.
set -uo pipefail

test_dir="$(cd "$(dirname "$0")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0
check() { # check <name> <command...>
  local name=$1
  shift
  if "$@"; then pass=$((pass + 1)); else fail=$((fail + 1)); echo "FAIL: $name" >&2; fi
}

# What fetch.sh takes from the script that sources it
here="$tmp/test"
# shellcheck disable=SC2034 # fetch.sh reads it
kube_version=1.37.0
export FETCH_WAITS="0 0 0"
mkdir -p "$here/charts" "$tmp/bin"
# shellcheck source=deploy/test/fetch.sh
source "$test_dir/fetch.sh"

# Both stand-ins count their calls in $tmp/calls and fail while $tmp/failures holds a number above 0.
cat >"$tmp/bin/kubeconform" <<'EOF'
#!/usr/bin/env bash
echo "kubeconform $*" >>"$STUB/calls"
left="$(cat "$STUB/failures")"
[ -e "$STUB/invalid" ] && { echo "game.yaml - Deployment game is invalid: additional properties 'x' not allowed"; exit 1; }
[ "$left" -gt 0 ] || { echo "Summary: 1 resource found - Valid: 1"; exit 0; }
echo $((left - 1)) >"$STUB/failures"
echo "game.yaml - Deployment game failed validation: error while downloading schema at https://example.invalid/deployment.json - received HTTP status 429"
exit 1
EOF
cat >"$tmp/bin/helm" <<'EOF'
#!/usr/bin/env bash
echo "helm $*" >>"$STUB/calls"
left="$(cat "$STUB/failures")"
[ "$left" -gt 0 ] && { echo $((left - 1)) >"$STUB/failures"; echo "Error: $(cat "$STUB/error")" >&2; exit 1; }
while [ $# -gt 0 ]; do [ "$1" = -d ] && dir=$2; shift; done
mkdir -p "$dir/hello" && echo 'name: hello' >"$dir/hello/Chart.yaml"
EOF
chmod +x "$tmp/bin/kubeconform" "$tmp/bin/helm"
export STUB="$tmp" PATH="$tmp/bin:$PATH"

setup() { # setup <failures> [helm's error]: a run of its own
  rm -rf "$tmp/charts" "$tmp/invalid" "$here/charts"/*.tgz
  : >"$tmp/calls"
  echo "$1" >"$tmp/failures"
  echo "${2:-response status code 429: toomanyrequests: Data limit exceeded}" >"$tmp/error"
}
calls() { test "$(wc -l <"$tmp/calls")" -eq "$1"; }

setup 0
check "schemas: a manifest that passes" kconform game.yaml >/dev/null
check "schemas: asked once, with the cluster's version" test "$(cat "$tmp/calls")" = "kubeconform -kubernetes-version 1.37.0 game.yaml"

setup 2
check "schemas: two failed downloads, then it passes" kconform game.yaml >/dev/null
check "schemas: asked three times" calls 3

setup 99
out="$(kconform game.yaml)"
check "schemas: a site that stays down fails the check" test $? -ne 0
check "schemas: after four tries" calls 4
check "schemas: and the reason is shown" grep -q "HTTP status 429" <<<"$out"

setup 0
touch "$tmp/invalid"
out="$(kconform game.yaml)"
check "schemas: a manifest that breaks its schema fails" test $? -ne 0
check "schemas: at once" calls 1

setup 0
check "charts: the folder of the chart" test "$(pull_chart hello https://charts.example.invalid 1.2.3)" = "$tmp/charts/hello-1.2.3/hello"
check "charts: from its repository, at its version" grep -qx "helm pull hello --repo https://charts.example.invalid --version 1.2.3 --untar -d $tmp/charts/hello-1.2.3" "$tmp/calls"
pull_chart hello https://charts.example.invalid 1.2.3 >/dev/null
check "charts: downloaded once per run" calls 1
pull_chart hello https://charts.example.invalid 1.2.4 >/dev/null
check "charts: another version is another download" calls 2

setup 0
pull_chart hello registry.example.invalid/charts 1.2.3 >/dev/null
check "charts: a repository without a scheme is an OCI registry" grep -q "^helm pull oci://registry.example.invalid/charts/hello --version 1.2.3 " "$tmp/calls"

setup 2
check "charts: two failed downloads, then it's there" test -f "$(pull_chart hello https://charts.example.invalid 1.2.3)/Chart.yaml"
check "charts: asked three times" calls 3

setup 99
out="$(pull_chart hello https://charts.example.invalid 1.2.3)"
check "charts: a repository that stays down fails" test $? -ne 0
check "charts: and names no folder" test -z "$out"
check "charts: after four tries" calls 4
check "charts: the reason is in the log" grep -q "Data limit exceeded" "$tmp/charts/hello-1.2.3.log"

# A copy of the chart, as deploy/test/charts keeps one
copy() { # copy <a line of its Chart.yaml>
  rm -rf "$tmp/made" && mkdir -p "$tmp/made/hello" "$here/charts" && echo "$1" >"$tmp/made/hello/Chart.yaml"
  tar -czf "$here/charts/hello-1.2.3.tgz" -C "$tmp/made" hello
}
setup 99
copy "name: hello"
dir="$(pull_chart hello registry.example.invalid/charts 1.2.3 2>"$tmp/note")"
check "copies: stands in for a repository that refuses" grep -qx "name: hello" "$dir/Chart.yaml"
check "copies: at once" calls 1
check "copies: and the run says so, with the reason" grep -q "note: hello 1.2.3 is its copy.*Data limit exceeded" "$tmp/note"
check "copies: nothing to compare it with then" copy_matches "$here/charts/hello-1.2.3.tgz"
check "copies: another version has none" test -z "$(pull_chart hello registry.example.invalid/charts 1.2.4)"

# A mistake in the add-on file has to fail here: the cluster has no copy.
for error in 'registry.example.invalid/charts/hello:1.2.3: not found' 'response status code 403: denied' 'dial tcp: lookup registry.example.invalid: no such host'; do
  setup 99 "$error"
  copy "name: hello"
  out="$(pull_chart hello registry.example.invalid/charts 1.2.3 2>"$tmp/note")"
  check "copies: not for \"$error\"" test -z "$out" -a ! -s "$tmp/note"
  check "copies: which is tried again, then fails" calls 4
done

setup 0
copy "name: hello"
dir="$(pull_chart hello registry.example.invalid/charts 1.2.3 2>"$tmp/note")"
check "copies: not used while the repository answers" test ! -s "$tmp/note"
check "copies: the same as the repository's chart" copy_matches "$here/charts/hello-1.2.3.tgz"
copy "name: changed"
out="$(copy_matches "$here/charts/hello-1.2.3.tgz")"
check "copies: one that differs from the repository's chart is refused" test $? -ne 0
check "copies: and the difference is shown" grep -q "changed" <<<"$out"

echo "fetch tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
