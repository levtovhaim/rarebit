#!/usr/bin/env bash
# shellcheck disable=SC2016 # each case's commands are single-quoted on purpose: eval runs them in the case's repository
# Tests for ci/promotion-guard.sh, run by make check (the ci-tests hook): a promotion pull request may change
# image-tags files and nothing else (ADR 0084). Each case is a throwaway repository with a base commit and a
# branch commit on top.
set -uo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
guard="$here/promotion-guard.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
pass=0
fail=0

bad() {
  fail=$((fail + 1))
  echo "FAIL: $*" >&2
}

# Pins as a promotion writes them: main-<sha7>@sha256:<64 hex digits>
digest="$(printf 'a%.0s' $(seq 64))"
old="main-0000000@sha256:$digest"
new="main-1234567@sha256:$digest"
export digest old new

# case <name> <expected exit> <commands run in the repository after the base commit>
case_() {
  local name=$1 want=$2 cmds=$3 repo rc=0
  repo="$(mktemp -d "$tmp/repo.XXXX")"
  (
    cd "$repo" || exit 99
    git init -q -b main
    git config user.email test@example.invalid
    git config user.name test
    mkdir -p deploy/apps/game deploy/apps/web deploy/envs/prod/game deploy/envs/prod/web deploy/envs/prod/platform
    echo 'image: {repository: rarebit/game}' >deploy/apps/game/values.yaml
    echo 'image: {repository: rarebit/web}' >deploy/apps/web/values.yaml
    echo "image: {tag: $old}" >deploy/envs/prod/game/image-tags.yaml
    echo "image: {tag: $old}" >deploy/envs/prod/web/image-tags.yaml
    echo 'addon: x' >deploy/envs/prod/platform/x.yaml
    echo 'x' >README.md
    git add -A && git commit -qm base
    eval "$cmds"
    git add -A && git commit -qm change --allow-empty
  ) >/dev/null 2>&1 || { bad "$name: setup failed"; return; }
  (cd "$repo" && bash "$guard" HEAD~1) >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$want" ]; then
    pass=$((pass + 1))
  else
    bad "$name: exit $rc, want $want"
    sed 's/^/    /' "$tmp/out" >&2
  fi
}

case_ "one image tag" 0 'echo "image: {tag: $new}" >deploy/envs/prod/game/image-tags.yaml'
case_ "two image tags, with a comment" 0 'printf "# promoted\nimage:\n  tag: %s\n" "$new" >deploy/envs/prod/game/image-tags.yaml; echo "image: {tag: $new}" >deploy/envs/prod/web/image-tags.yaml'
case_ "a new image-tags file for a service" 0 'mkdir -p deploy/envs/staging/game; echo "image: {tag: $new}" >deploy/envs/staging/game/image-tags.yaml'
case_ "an image tag and a workflow" 1 'echo "image: {tag: $new}" >deploy/envs/prod/game/image-tags.yaml; mkdir -p .github/workflows; echo x >.github/workflows/x.yml'
case_ "an image tag and this guard, rewritten" 1 'echo "image: {tag: $new}" >deploy/envs/prod/game/image-tags.yaml; mkdir -p ci; echo "exit 0" >ci/promotion-guard.sh'
# What each file holds: image.tag only, a main build by digest
case_ "a tag without a digest" 1 'echo "image: {tag: main-1234567}" >deploy/envs/prod/game/image-tags.yaml'
case_ "a pull request build" 1 'echo "image: {tag: pr-12-1234567@sha256:$digest}" >deploy/envs/prod/game/image-tags.yaml'
case_ "a short digest" 1 'echo "image: {tag: main-1234567@sha256:abc}" >deploy/envs/prod/game/image-tags.yaml'
case_ "a repository beside the tag" 1 'echo "image: {tag: $new, repository: someone/game}" >deploy/envs/prod/game/image-tags.yaml'
case_ "a registry beside the tag" 1 'echo "image: {tag: $new, registry: docker.io}" >deploy/envs/prod/game/image-tags.yaml'
case_ "another key beside image" 1 'printf "image: {tag: %s}\nreplicas: 9\n" "$new" >deploy/envs/prod/game/image-tags.yaml'
case_ "a tag that isn't a string" 1 'echo "image: {tag: [$new]}" >deploy/envs/prod/game/image-tags.yaml'
case_ "a file that isn't YAML" 1 'echo "image: {tag: " >deploy/envs/prod/game/image-tags.yaml'
case_ "a deleted image-tags file" 1 'git rm -q deploy/envs/prod/web/image-tags.yaml'
case_ "an environment's values" 1 'echo "replicas: 9" >deploy/envs/prod/game/values.yaml'
case_ "an add-on named image-tags.yaml" 1 'echo "addon: image-tags" >deploy/envs/prod/platform/image-tags.yaml'
case_ "a service that isn't in deploy/apps" 1 'mkdir -p deploy/envs/prod/evil; echo "image: {tag: x}" >deploy/envs/prod/evil/image-tags.yaml'
case_ "an image-tags file one level too deep" 1 'mkdir -p deploy/envs/prod/game/x; echo "image: {tag: x}" >deploy/envs/prod/game/x/image-tags.yaml'
case_ "a deleted file elsewhere" 1 'git rm -q README.md'
case_ "a rename out of the lane" 1 'git mv deploy/envs/prod/game/image-tags.yaml deploy/envs/prod/game/values.yaml'
case_ "nothing changed" 2 ':'

rc=0
bash "$guard" no-such-commit >/dev/null 2>&1 || rc=$?
if [ "$rc" = 2 ]; then pass=$((pass + 1)); else bad "an unknown base: exit $rc, want 2"; fi

# --stdin: the paths ci/promote.sh reads from GitHub's compare, one per line, checked in the repository it runs in.
repo="$(mktemp -d "$tmp/stdin.XXXX")"
(cd "$repo" && git init -q -b main && mkdir -p deploy/apps/game deploy/apps/web) >/dev/null 2>&1
stdin_case() { # stdin_case <name> <expected exit> <paths>
  local rc=0
  (cd "$repo" && printf '%s' "$3" | bash "$guard" --stdin) >"$tmp/out" 2>&1 || rc=$?
  if [ "$rc" = "$2" ]; then pass=$((pass + 1)); else bad "--stdin, $1: exit $rc, want $2"; sed 's/^/    /' "$tmp/out" >&2; fi
}
stdin_case "two image tags" 0 $'deploy/envs/prod/game/image-tags.yaml\ndeploy/envs/prod/web/image-tags.yaml\n'
stdin_case "an image tag and the guard itself" 1 $'deploy/envs/prod/game/image-tags.yaml\nci/promotion-guard.sh\n'
stdin_case "a renamed file's old name outside the lane" 1 $'deploy/envs/prod/game/image-tags.yaml\ndeploy/envs/prod/game/values.yaml\n'
stdin_case "a service not in deploy/apps" 1 $'deploy/envs/prod/evil/image-tags.yaml\n'
stdin_case "nothing" 2 ''
stdin_case "an empty line" 2 $'\n'

echo "promotion-guard tests: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
