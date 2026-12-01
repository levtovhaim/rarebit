#!/usr/bin/env bash
# A promotion pull request changes image tags and nothing else (ADR 0084).
#
#   bash ci/promotion-guard.sh <base>     run in the changes job for a pull request from a promote/ branch
#
# The promoter GitHub App opens those pull requests and turns on auto-merge, and the files they change have no
# code owner (.github/CODEOWNERS), so they merge without a person once ci-ok passes. This keeps that lane narrow:
# every file the branch adds, changes, deletes or renames is a deploy/envs/<env>/<service>/image-tags.yaml for a
# service in deploy/apps (an environment's add-ons are never one). What each file holds, a main build by digest,
# is the deploy check's (deploy/test/render.sh). Something else pushed onto such a branch fails ci-ok, so
# auto-merge never takes it.
#
# Exits 0 when every changed path is an image-tags file, 1 when one isn't (each printed), 2 on bad input.
set -euo pipefail

die() {
  printf 'promotion-guard: %s\n' "$*" >&2
  exit 2
}

[ $# -eq 1 ] || die "usage: bash ci/promotion-guard.sh <base>"
base=$1
git rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "no commit $base"
root="$(git rev-parse --show-toplevel)"

# Both sides of a rename count: -z keeps any name intact, --no-renames lists each side as its own path.
mapfile -d '' paths < <(git diff --name-only --no-renames -z "$base" HEAD)
[ "${#paths[@]}" -gt 0 ] || die "the branch changes nothing against $base"

bad=0
for p in "${paths[@]}"; do
  if [[ $p =~ ^deploy/envs/([a-z0-9-]+)/([a-z0-9-]+)/image-tags\.yaml$ ]] &&
    [ "${BASH_REMATCH[2]}" != platform ] && [ -d "$root/deploy/apps/${BASH_REMATCH[2]}" ]; then
    continue
  fi
  printf 'promotion-guard: %q is not an image-tags file: a promotion changes image tags only\n' "$p" >&2
  bad=1
done
[ "$bad" = 0 ] && printf 'promotion-guard: %d image-tags file(s), nothing else\n' "${#paths[@]}"
exit "$bad"
