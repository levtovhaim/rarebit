#!/usr/bin/env bash
# The mise-tools action's install step: the .mise.toml tools named in TOOLS (separated by spaces), then
# their directories on GITHUB_PATH. Tested by ci/test-mise-install.sh.
#
# A download from GitHub sometimes fails in a way the next try doesn't repeat: an attestation that isn't a
# cosign bundle ("expected value at line 2 column 1"), or a lockfile check that fails before anything is
# downloaded. So a failed install is tried again, up to INSTALL_TRIES times (default 3), waiting
# INSTALL_PAUSE seconds (default 15) times the number of the try that failed. mise skips the tools an
# earlier try installed, and every try checks what it downloads the same way, so a download that fails
# its checksum or signature fails every try, and the job with it. Each failed try leaves a warning on the
# run, so the flakes stay visible.
set -euo pipefail

tries="${INSTALL_TRIES:-3}"
pause="${INSTALL_PAUSE:-15}"
[[ $tries =~ ^[1-9][0-9]*$ && $pause =~ ^[0-9]+$ ]] || {
  echo "::error::INSTALL_TRIES must be a whole number above 0, and INSTALL_PAUSE a whole number of seconds"
  exit 1
}

read -ra tools <<<"${TOOLS:-}"
# Fail closed: without .mise.toml, or for a tool it doesn't pin, `mise install` would take the newest
# release instead of the pin.
[ -f .mise.toml ] || { echo "::error::no .mise.toml in $PWD: check it out (a sparse checkout must list it)"; exit 1; }
for tool in "${tools[@]}"; do
  [ -n "$(mise current "$tool" 2>/dev/null)" ] || { echo "::error::.mise.toml pins no version of '$tool'"; exit 1; }
done

log="$(mktemp)"
trap 'rm -f "$log"' EXIT
esc=$'\033'
try=1
until mise install "${tools[@]}" 2>&1 | tee "$log"; do
  # mise marks each tool that failed with ✗: those lines, without colors, are the try's warnings. A % would
  # start an escape in a workflow command, so it's written as %25.
  warned=0
  while IFS= read -r line; do
    echo "::warning title=mise install (try $try of $tries)::${line//%/%25}"
    warned=1
  done < <(sed "s/${esc}\[[0-9;]*m//g" "$log" | grep -aF '✗' || true)
  [ "$warned" = 1 ] || echo "::warning title=mise install (try $try of $tries)::mise install failed: its output is above"
  if [ "$try" -ge "$tries" ]; then
    echo "::error::mise install failed $tries times in a row: the warnings name the tools"
    exit 1
  fi
  sleep $((pause * try))
  try=$((try + 1))
done
mise bin-paths >>"$GITHUB_PATH"
mise ls --installed
