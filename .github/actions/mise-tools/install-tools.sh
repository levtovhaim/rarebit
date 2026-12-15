#!/usr/bin/env bash
# The mise-tools action's install step: the .mise.toml tools named in TOOLS (separated by spaces), each
# from its mise.lock entry only (MISE_LOCKED=1, ADR 0164). The action puts their directories on
# GITHUB_PATH once this succeeds. Tested by ci/test-mise-install.sh.
#
# A download from GitHub sometimes fails in a way the next try doesn't repeat: an attestation that isn't a
# cosign bundle ("expected value at line 2 column 1"), or a lockfile check that fails before anything is
# downloaded. So a failed install is tried again, up to INSTALL_TRIES times (1 to 9, default 3), waiting
# INSTALL_PAUSE seconds (0 to 999, default 15) times the number of the try that failed. mise starts each
# try of a tool from empty folders and counts it as installed only once its checks passed, so a retry
# can't install anything unchecked. A download that fails its check (a checksum, signature or attestation
# that doesn't match) isn't tried again: that's a sign of a changed file, not a flake. Each failed try
# leaves a warning on the run, so the flakes stay visible.
set -euo pipefail

tries="${INSTALL_TRIES:-3}"
pause="${INSTALL_PAUSE:-15}"
[[ $tries =~ ^[1-9]$ && $pause =~ ^(0|[1-9][0-9]{0,2})$ ]] || {
  echo "::error::INSTALL_TRIES must be 1 to 9, and INSTALL_PAUSE 0 to 999 seconds without a leading zero"
  exit 1
}

read -ra tools <<<"${TOOLS:-}"
# Fail closed: without .mise.toml, or for a tool it doesn't pin, `mise install` would take the newest
# release instead of the pin.
[ -f .mise.toml ] || { echo "::error::no .mise.toml in $PWD: check it out (a sparse checkout must list it)"; exit 1; }
for tool in "${tools[@]}"; do
  [ -n "$(mise current "$tool" 2>/dev/null)" ] || { echo "::error::.mise.toml pins no version of '$tool'"; exit 1; }
done
# Every download comes from mise.lock (ADR 0164): its URL, and the checksum it must match. With
# MISE_LOCKED=1, a tool or platform the lock doesn't hold fails the install instead of being resolved
# fresh from GitHub or a registry, and without the lock mise would resolve everything fresh.
[ -f mise.lock ] || { echo "::error::no mise.lock in $PWD: check it out (a sparse checkout must list it)"; exit 1; }
export MISE_LOCKED=1
# A pipx tool installs through uv from its locked sidecar, by hash. A package with no wheel for this platform
# then fails the install (uv's --no-build) instead of being built from its source distribution: a build
# fetches its build requirements (setuptools, Cython...) from PyPI, with no hash and no age floor, and runs
# them here. Only for this install: in mise's [env] it would also stop uv from building platform/cli itself.
export UV_NO_BUILD=1
# Only .mise.toml, and so only mise.lock. Any other config file mise reads here (a committed
# mise.local.toml, mise.<env>.toml from MISE_ENV or .miserc.toml, .tool-versions, .config/mise.toml, a
# global config) pins tools of its own, and can bring a lock of its own (mise.local.lock) that
# MISE_LOCKED=1 accepts just the same.
configs="$(mise config ls --json | sed -n 's/^ *"path": *"\(.*\)",\{0,1\}$/\1/p')"
case "$configs" in
  "$PWD/.mise.toml" | "$(pwd -P)/.mise.toml") ;;
  *)
    configs="${configs//%/%25}"
    echo "::error::mise reads config here other than .mise.toml, so it wouldn't install only from mise.lock: ${configs//$'\n'/, }"
    exit 1
    ;;
esac

# mise's words for a download that failed its check, not just the check's own plumbing (mise 2026.11.10:
# crates/mise-util/src/hash.rs, src/backend/aqua.rs, src/backend/github.rs), a locked Python package graph
# (a pipx tool's sidecar under .mise/locks) that was edited, and a tool or platform the lock or a sidecar
# doesn't hold (as mise 2026.11.9 and 2026.11.10 print them): none is a flake, so none is tried again.
# An edited sidecar's message names the sidecar too, so the order of the two checks below matters.
tampered='checksum mismatch|verification returned false|downgrade attack|invalid signature|digest mismatch'
unlocked='is not in the lockfile|no lockfile URL found|dependency sidecar'
# uv's words for a locked Python package with no wheel for this platform, under UV_NO_BUILD (uv 0.13.8).
nowheel='building from source is disabled'
log="$(mktemp)"
plain="$(mktemp)"
lock="$(mktemp)"
trap 'rm -f "$log" "$plain" "$lock"' EXIT
cp mise.lock "$lock"
esc=$'\033'
cr=$'\r'
try=1
while :; do
  # mise's output is shown as it comes, with workflow commands off, so nothing in it (a release's name, a
  # registry's error text) can run one. Only this script knows the token that turns them back on, a new
  # one for each try.
  token="$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')"
  echo "::stop-commands::$token"
  rc=0
  mise install "${tools[@]}" 2>&1 | tee "$log" || rc=$?
  echo "::$token::"
  if [ "$rc" = 0 ]; then
    break
  fi
  sed "s/${esc}\[[0-9;]*m//g" "$log" >"$plain"
  # mise marks each tool that failed with ✗: those lines are the try's warnings. In a workflow command's
  # text, a % starts an escape and a carriage return ends the line (text after it would run as a command
  # of its own), so they're written as %25 and %0D.
  warned=0
  while IFS= read -r line; do
    line="${line//%/%25}"
    echo "::warning title=mise install (try $try of $tries)::${line//$cr/%0D}"
    warned=1
  done < <(grep -aF '✗' "$plain" || true)
  [ "$warned" = 1 ] || echo "::warning title=mise install (try $try of $tries)::mise install failed: its output is above"
  if grep -qaiE "$tampered" "$plain"; then
    echo "::error::a download failed its checksum or signature check, so it isn't tried again: see the warnings and docs/runbooks/ci-checks.md"
    exit 1
  fi
  if grep -qaiE "$unlocked" "$plain"; then
    echo "::error::mise.lock (or its sidecar under .mise/locks) has no entry for a tool on this platform, so it isn't tried again: run mise lock (docs/runbooks/ci-checks.md)"
    exit 1
  fi
  if grep -qaiE "$nowheel" "$plain"; then
    echo "::error::a pipx tool's locked Python package has no wheel for this platform, and CI builds none from source, so it isn't tried again (docs/runbooks/ci-checks.md)"
    exit 1
  fi
  if [ "$try" -ge "$tries" ]; then
    echo "::error::mise install failed $tries times in a row: the warnings name the tools"
    exit 1
  fi
  sleep $((pause * try))
  try=$((try + 1))
done

# An install that wrote to the lock installed something the lock didn't pin as it stood.
cmp -s mise.lock "$lock" || {
  echo "::error::mise install changed mise.lock: regenerate it with mise lock and commit it (docs/runbooks/ci-checks.md)"
  exit 1
}
