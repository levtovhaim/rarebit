#!/usr/bin/env bash
# Tests for .github/actions/mise-tools/install-tools.sh, run by make check (the ci-tests hook): it refuses
# a tool .mise.toml doesn't pin, tries a failed install again a bounded number of times, warns once per
# failed tool and try, and fails the job when every try fails.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
script="$here/../.github/actions/mise-tools/install-tools.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

# A fake mise. `current` prints a version, except for the tools in UNPINNED. `install` counts its calls in
# $STATE/installs and fails while the count is at most FAILS: with a failed-tool line like mise's (colors,
# a %), or, with QUIET=1, without one.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/mise" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  current)
    case " ${UNPINNED-} " in *" $2 "*) exit 0 ;; esac
    echo 1.0.0
    ;;
  install)
    n=$(($(cat "$STATE/installs" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$STATE/installs"
    if [ "$n" -le "${FAILS:-0}" ]; then
      [ "${QUIET-}" = 1 ] ||
        printf 'mise \033[38;5;9m✗\033[0m \033[34mtrivy\033[0m@0.76.2  3.8s · failed: 100%% broken\n' >&2
      echo 'mise ERROR installation failed' >&2
      exit 1
    fi
    echo 'mise ✓ trivy@0.76.2'
    ;;
  bin-paths) echo /fake/bin ;;
  ls) echo 'trivy 0.76.2' ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/mise"

# case <name> <expected exit> <expected install calls> <expected warnings> [VAR=value ...]
# Runs the script in a fresh folder with a .mise.toml (NO_CONFIG=1: without one) and TOOLS="jq trivy".
n=0
case_() {
  local name=$1 want=$2 want_installs=$3 want_warnings=$4 rc=0 dir installs warnings
  shift 4
  n=$((n + 1))
  dir="$tmp/case$n"
  mkdir -p "$dir/repo" "$dir/state"
  : >"$dir/path"
  case " $* " in *" NO_CONFIG=1 "*) ;; *) : >"$dir/repo/.mise.toml" ;; esac
  (cd "$dir/repo" && env PATH="$tmp/bin:$PATH" STATE="$dir/state" GITHUB_PATH="$dir/path" \
    TOOLS="jq trivy" INSTALL_PAUSE=0 "$@" bash "$script") >"$dir/out" 2>&1 || rc=$?
  installs="$(cat "$dir/state/installs" 2>/dev/null || echo 0)"
  warnings="$(grep -c '^::warning' "$dir/out")"
  if [ "$rc" != "$want" ] || [ "$installs" != "$want_installs" ] || [ "$warnings" != "$want_warnings" ]; then
    bad "$name: exit $rc (want $want), installs $installs (want $want_installs), warnings $warnings (want $want_warnings)"
    sed 's/^/    /' "$dir/out" >&2
    return
  fi
  # The tools' directories reach later steps only when the install succeeded.
  if [ "$rc" = 0 ] && ! grep -qx /fake/bin "$dir/path"; then
    bad "$name: GITHUB_PATH lacks the tools' directories"
    return
  fi
  if [ "$rc" != 0 ] && [ -s "$dir/path" ]; then
    bad "$name: GITHUB_PATH written by a failed install"
    return
  fi
  pass=$((pass + 1))
}

case_ "the first try installs everything" 0 1 0
case_ "one failed try, then the next installs" 0 2 1 FAILS=1
case_ "two failed tries, then the last installs" 0 3 2 FAILS=2
case_ "every try fails" 1 3 3 FAILS=99
case_ "one try when INSTALL_TRIES=1" 1 1 1 FAILS=99 INSTALL_TRIES=1
case_ "five tries when INSTALL_TRIES=5" 0 5 4 FAILS=4 INSTALL_TRIES=5
case_ "a failure without a failed-tool line still warns" 0 2 1 FAILS=1 QUIET=1
case_ "a tool .mise.toml doesn't pin" 1 0 0 UNPINNED=trivy
case_ "no .mise.toml" 1 0 0 NO_CONFIG=1
case_ "INSTALL_TRIES=0" 1 0 0 INSTALL_TRIES=0
case_ "INSTALL_TRIES not a number" 1 0 0 INSTALL_TRIES=x
case_ "INSTALL_PAUSE not a number" 1 0 0 INSTALL_PAUSE=-1

# The warning names the tool without mise's colors, with its % escaped for the workflow command, and an
# exhausted install ends with an error.
dir="$tmp/warning"
mkdir -p "$dir/repo" "$dir/state"
: >"$dir/repo/.mise.toml"
(cd "$dir/repo" && env PATH="$tmp/bin:$PATH" STATE="$dir/state" GITHUB_PATH="$dir/path" TOOLS=trivy \
  INSTALL_PAUSE=0 INSTALL_TRIES=2 FAILS=99 bash "$script") >"$dir/out" 2>&1
want='::warning title=mise install (try 1 of 2)::mise ✗ trivy@0.76.2  3.8s · failed: 100%25 broken'
if grep -qxF "$want" "$dir/out" && grep -q '^::error::mise install failed 2 times in a row' "$dir/out"; then
  pass=$((pass + 1))
else
  bad "warning text: want the line '$want' and the error"
  sed 's/^/    /' "$dir/out" >&2
fi

echo "test-mise-install: $pass passed, $fail failed"
[ "$fail" = 0 ]
