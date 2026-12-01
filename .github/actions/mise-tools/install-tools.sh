#!/usr/bin/env bash
# The mise-tools action's install step: the .mise.toml tools named in TOOLS (separated by spaces). The
# action puts their directories on GITHUB_PATH once this succeeds. Tested by ci/test-mise-install.sh.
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

# mise's words for a download that failed its check, not just the check's own plumbing (mise 2026.11.10:
# crates/mise-util/src/hash.rs, src/backend/aqua.rs, src/backend/github.rs).
tampered='checksum mismatch|verification returned false|downgrade attack|invalid signature'
log="$(mktemp)"
plain="$(mktemp)"
trap 'rm -f "$log" "$plain"' EXIT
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
  if [ "$try" -ge "$tries" ]; then
    echo "::error::mise install failed $tries times in a row: the warnings name the tools"
    exit 1
  fi
  sleep $((pause * try))
  try=$((try + 1))
done
