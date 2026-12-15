#!/usr/bin/env bash
# Tests for .github/actions/mise-tools/install-tools.sh, run by make check (the ci-tests hook): it refuses
# a tool .mise.toml doesn't pin, installs only from mise.lock (MISE_LOCKED=1; no lock, another mise config
# file, or an install that changes the lock, fails), tries a failed install again a bounded number of
# times but never one that failed its
# checksum or signature check or that the lock doesn't hold, warns once per failed tool and try, and keeps
# mise's output from running workflow commands.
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

# A fake mise. `current` prints a version, except for the tools in UNPINNED. `config ls --json` lists
# .mise.toml, then each file named in EXTRA_CONFIG, as mise does. `install` prints a line that would be a
# workflow command, records MISE_LOCKED and UV_NO_BUILD in $STATE, counts its calls in $STATE/installs and fails
# while the count is at most FAILS: with a failed-tool line like mise's (colors, then MSG), or, with
# QUIET=1, without one. With TOUCH_LOCK=1, a successful install appends a line to mise.lock.
mkdir -p "$tmp/bin"
cat >"$tmp/bin/mise" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  current)
    case " ${UNPINNED-} " in *" $2 "*) exit 0 ;; esac
    echo 1.0.0
    ;;
  config)
    [ "$2 $3" = "ls --json" ] || exit 2
    echo '['
    sep=''
    for f in .mise.toml ${EXTRA_CONFIG-}; do
      printf '%s  {\n    "path": "%s",\n    "tools": [\n      "jq"\n    ],\n    "override": false\n  }' \
        "$sep" "$PWD/$f"
      sep=$',\n'
    done
    printf '\n]\n'
    ;;
  install)
    echo '::notice::printed by mise'
    echo "${MISE_LOCKED-unset}" >"$STATE/locked"
    echo "${UV_NO_BUILD-unset}" >"$STATE/nobuild"
    n=$(($(cat "$STATE/installs" 2>/dev/null || echo 0) + 1))
    echo "$n" >"$STATE/installs"
    if [ "$n" -le "${FAILS:-0}" ]; then
      [ "${QUIET-}" = 1 ] ||
        printf 'mise \033[38;5;9m✗\033[0m \033[34mtrivy\033[0m@0.76.2  3.8s · failed: %s\n' "${MSG-100% broken}" >&2
      echo 'mise ERROR installation failed' >&2
      exit 1
    fi
    [ "${TOUCH_LOCK-}" != 1 ] || echo '[[tools.trivy]]' >>mise.lock
    echo 'mise ✓ trivy@0.76.2'
    ;;
  *) exit 2 ;;
esac
EOF
chmod +x "$tmp/bin/mise"

# run <dir> [VAR=value ...]: the script in <dir>/repo, with a .mise.toml there unless NO_CONFIG=1, and a
# mise.lock unless NO_LOCK=1.
run() {
  local dir=$1
  shift
  mkdir -p "$dir/repo" "$dir/state"
  case " $* " in *" NO_CONFIG=1 "*) ;; *) : >"$dir/repo/.mise.toml" ;; esac
  case " $* " in *" NO_LOCK=1 "*) ;; *) echo 'lockfile_version = 4' >"$dir/repo/mise.lock" ;; esac
  (cd "$dir/repo" && env PATH="$tmp/bin:$PATH" STATE="$dir/state" TOOLS="jq trivy" INSTALL_PAUSE=0 "$@" \
    bash "$script") >"$dir/out" 2>&1
}

# case_ <name> <expected exit> <expected install calls> <expected warnings> [VAR=value ...]
n=0
case_() {
  local name=$1 want=$2 want_installs=$3 want_warnings=$4 rc=0 dir installs warnings
  shift 4
  n=$((n + 1))
  dir="$tmp/case$n"
  run "$dir" "$@" || rc=$?
  installs="$(cat "$dir/state/installs" 2>/dev/null || echo 0)"
  warnings="$(grep -c '^::warning' "$dir/out")"
  if [ "$rc" = "$want" ] && [ "$installs" = "$want_installs" ] && [ "$warnings" = "$want_warnings" ]; then
    pass=$((pass + 1))
  else
    bad "$name: exit $rc (want $want), installs $installs (want $want_installs), warnings $warnings (want $want_warnings)"
    sed 's/^/    /' "$dir/out" >&2
  fi
}

case_ "the first try installs everything" 0 1 0
case_ "one failed try, then the next installs" 0 2 1 FAILS=1
case_ "two failed tries, then the last installs" 0 3 2 FAILS=2
case_ "every try fails" 1 3 3 FAILS=99
case_ "one try when INSTALL_TRIES=1" 1 1 1 FAILS=99 INSTALL_TRIES=1
case_ "five tries when INSTALL_TRIES=5" 0 5 4 FAILS=4 INSTALL_TRIES=5
case_ "a failure without a failed-tool line still warns" 0 2 1 FAILS=1 QUIET=1
case_ "the attestation that wasn't a bundle is tried again" 0 2 1 FAILS=1 \
  MSG='cosign bundle-based verification failed: Unsupported attestation format: not a sigstore or cosign bundle: expected value at line 2 column 1'
case_ "a checksum mismatch isn't tried again" 1 1 1 FAILS=99 \
  MSG='Checksum mismatch for file /tmp/x.tgz: Expected: sha256:00 Actual: sha256:11'
case_ "a signature that doesn't match isn't tried again" 1 1 1 FAILS=99 \
  MSG='cosign bundle-based verification returned false'
case_ "an attestation that doesn't match isn't tried again" 1 1 1 FAILS=99 \
  MSG='GitHub artifact attestations verification returned false'
case_ "a downgrade isn't tried again" 1 1 1 FAILS=99 MSG='downgrade attack'
case_ "an invalid signature isn't tried again" 1 1 1 FAILS=99 \
  MSG='P-256 signature verification failed: invalid signature'
case_ "a sidecar whose digest doesn't match isn't tried again" 1 1 1 FAILS=99 \
  MSG='dependency sidecar /x/.mise/locks/pipx-yamllint/1.38.0: digest mismatch; run mise lock to repair it'
case_ "a tool the lock doesn't hold isn't tried again" 1 1 1 FAILS=99 MSG='jq@1.8.2 is not in the lockfile'
case_ "a platform the lock doesn't hold isn't tried again" 1 1 1 FAILS=99 \
  MSG='No lockfile URL found for jq@1.8.2 on platform linux-x64 (--locked mode)'
case_ "a missing sidecar isn't tried again" 1 1 1 FAILS=99 \
  MSG='dependency sidecar /x/.mise/locks/pipx-yamllint/1.38.0: No such file or directory (os error 2); run mise lock to repair it'
case_ "a committed mise.local.toml (with a lock of its own)" 1 0 0 EXTRA_CONFIG=mise.local.toml
case_ "a mise.<env>.toml from MISE_ENV or .miserc.toml" 1 0 0 EXTRA_CONFIG=mise.ci.toml
case_ "a .tool-versions and a .config/mise.toml" 1 0 0 'EXTRA_CONFIG=.tool-versions .config/mise.toml'
case_ "an install that changes mise.lock" 1 1 0 TOUCH_LOCK=1
case_ "a tool .mise.toml doesn't pin" 1 0 0 UNPINNED=trivy
case_ "no .mise.toml" 1 0 0 NO_CONFIG=1
case_ "no mise.lock" 1 0 0 NO_LOCK=1
case_ "INSTALL_TRIES=0" 1 0 0 INSTALL_TRIES=0
case_ "INSTALL_TRIES=10" 1 0 0 INSTALL_TRIES=10
case_ "INSTALL_TRIES not a number" 1 0 0 INSTALL_TRIES=x
case_ "INSTALL_PAUSE negative" 1 0 0 INSTALL_PAUSE=-1
case_ "INSTALL_PAUSE with a leading zero (octal in bash)" 1 0 0 INSTALL_PAUSE=08
case_ "INSTALL_PAUSE over 999" 1 0 0 INSTALL_PAUSE=1000

# check <name> <condition...>: one more test, passing when the condition holds.
check() {
  local name=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
  else
    bad "$name"
    sed 's/^/    /' "$dir/out" >&2
  fi
}

# The warning names the tool without mise's colors, with its % escaped, and the last failure is an error.
dir="$tmp/text"
run "$dir" TOOLS=trivy INSTALL_TRIES=2 FAILS=99
check "the warning's text" grep -qxF \
  '::warning title=mise install (try 1 of 2)::mise ✗ trivy@0.76.2  3.8s · failed: 100%25 broken' "$dir/out"
check "the last failure is an error" grep -q '^::error::mise install failed 2 times in a row' "$dir/out"

# mise installs with MISE_LOCKED=1, and each refusal says why.
dir="$tmp/locked"
run "$dir"
check "mise install gets MISE_LOCKED=1" grep -qx 1 "$dir/state/locked"
check "mise install gets UV_NO_BUILD=1" grep -qx 1 "$dir/state/nobuild"
dir="$tmp/nowheel"
run "$dir" FAILS=99 \
  MSG="error: Distribution pyyaml==6.0.4 can't be installed because it is marked as --no-build but has no binary distribution; Wheels are required for pyyaml because building from source is disabled"
check "a package with no wheel: the error says so" \
  grep -qF "::error::a pipx tool's locked Python package has no wheel for this platform" "$dir/out"
check "a package with no wheel isn't tried again" grep -qx 1 "$dir/state/installs"
dir="$tmp/nolock"
run "$dir" NO_LOCK=1
check "no lock: the error names it" grep -q '^::error::no mise.lock in ' "$dir/out"
dir="$tmp/unlocked"
run "$dir" FAILS=99 MSG='jq@1.8.2 is not in the lockfile'
check "a tool the lock doesn't hold: the error says so" \
  grep -qF '::error::mise.lock (or its sidecar under .mise/locks) has no entry for a tool' "$dir/out"
dir="$tmp/sidecar"
run "$dir" FAILS=99 \
  MSG='dependency sidecar /x/.mise/locks/pipx-yamllint/1.38.0: digest mismatch; run mise lock to repair it'
check "an edited sidecar is a failed check, not a missing entry" \
  grep -q '^::error::a download failed its checksum or signature check' "$dir/out"
dir="$tmp/config"
run "$dir" 'EXTRA_CONFIG=mise.local.toml mise.ci.toml'
check "another config: the error names each file" grep -qF \
  "::error::mise reads config here other than .mise.toml, so it wouldn't install only from mise.lock: $dir/repo/.mise.toml, $dir/repo/mise.local.toml, $dir/repo/mise.ci.toml" \
  "$dir/out"
dir="$tmp/touched"
run "$dir" TOUCH_LOCK=1
check "a changed lock: the error says so" grep -q '^::error::mise install changed mise.lock' "$dir/out"

# A carriage return in mise's text can't start a command of its own once the colors are gone.
dir="$tmp/cr"
run "$dir" FAILS=1 MSG=$'x\r\033[1m::add-mask::SECRET'
check "a carriage return is escaped" grep -qF '%0D::add-mask::SECRET' "$dir/out"
no_cr_in_warnings() { [ "$(grep '^::warning' "$1" | grep -c $'\r')" = 0 ]; }
check "no warning holds a carriage return" no_cr_in_warnings "$dir/out"

# Every try's output from mise sits between ::stop-commands:: and the resume with the same token, a fresh
# 32-character hexadecimal one, and the script's own warnings come after it.
dir="$tmp/stop"
run "$dir" FAILS=1
fenced() {
  awk '
    /^::stop-commands::[0-9a-f]{32}$/ { if (open) exit 1; open = 1; token = substr($0, 18); tokens++; next }
    open && $0 == "::" token "::" { open = 0; next }
    /^::notice::printed by mise$/ { if (!open) exit 1; inside++ }
    /^::warning/ { if (open) exit 1 }
    END { exit !(tokens == 2 && inside == 2 && !open) }
  ' "$1"
}
check "mise's output can't run workflow commands" fenced "$dir/out"
own_tokens() {
  [ "$(grep -c '^::stop-commands::' "$1")" = 2 ] && [ "$(grep '^::stop-commands::' "$1" | sort -u | wc -l)" -eq 2 ]
}
check "each try gets its own token" own_tokens "$dir/out"

echo "test-mise-install: $pass passed, $fail failed"
[ "$fail" = 0 ]
