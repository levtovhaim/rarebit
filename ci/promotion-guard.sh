#!/usr/bin/env bash
# A promotion pull request changes image tags and nothing else (ADR 0084).
#
#   bash promotion-guard.sh <base>     ci.yml's ci-ok job, on a pull request from a promote/ branch or opened by the
#                                      promoter App, with the base commit's own copy of this script
#   bash ci/promotion-guard.sh --stdin the changed paths one per line on stdin: ci/promote.sh, from main's own copy,
#                                      on GitHub's compare of a promotion branch with main (paths only)
#
# The promoter GitHub App opens those pull requests and turns on auto-merge, the files they change have no code owner
# (.github/CODEOWNERS), and no approval is required: they merge once ci-ok passes. This keeps that lane narrow:
#   - every path the branch adds, changes, deletes or renames is a deploy/envs/<env>/<service>/image-tags.yaml for a
#     service in deploy/apps (an environment's add-ons are never one), and still exists;
#   - each holds image.tag and nothing else, a main build by digest: main-<sha7>@sha256:<64 hex>. The repository
#     isn't the file's to say (deploy/apps/<service> names the main one), so it's always a main image.
# ci-ok runs the BASE commit's copy, not the pull request's: the App may write any file but a workflow, so a branch
# that also rewrote this script, or ci-ok.sh, still fails here.
#
# Exits 0 when the change is a promotion, 1 when it isn't (each reason printed), 2 on bad input.
set -euo pipefail

die() {
  printf 'promotion-guard: %s\n' "$*" >&2
  exit 2
}

pin='^main-[0-9a-f]{7}@sha256:[0-9a-f]{64}$'

[ $# -eq 1 ] || die "usage: bash ci/promotion-guard.sh <base> | --stdin"
root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "run it inside the repository"
contents=false
if [ "$1" = --stdin ]; then
  mapfile -t paths
else
  base=$1
  git rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "no commit $base"
  yq --version 2>/dev/null | grep -qE 'version v?4\.' || die "needs mikefarah yq v4"
  command -v jq >/dev/null || die "needs jq"
  contents=true
  # Both sides of a rename count: -z keeps any name intact, --no-renames lists each side as its own path.
  mapfile -d '' paths < <(git diff --name-only --no-renames -z "$base" HEAD)
fi
# Fails closed: nothing to check is never a promotion.
[ "${#paths[@]}" -gt 0 ] && [ -n "${paths[*]}" ] || die "no changed path to check"

bad=0
for p in "${paths[@]}"; do
  if ! [[ $p =~ ^deploy/envs/([a-z0-9-]+)/([a-z0-9-]+)/image-tags\.yaml$ ]] ||
    [ "${BASH_REMATCH[2]}" = platform ] || [ ! -d "$root/deploy/apps/${BASH_REMATCH[2]}" ]; then
    printf 'promotion-guard: %q is not an image-tags file: a promotion changes image tags only\n' "$p" >&2
    bad=1
    continue
  fi
  [ "$contents" = true ] || continue
  if [ ! -f "$root/$p" ]; then
    printf 'promotion-guard: %q is deleted: a promotion changes a pin, never removes one\n' "$p" >&2
    bad=1
  elif ! yq -o=json '.' "$root/$p" 2>/dev/null | jq -e --arg pin "$pin" 'type == "object" and keys == ["image"] and
      (.image | type == "object" and keys == ["tag"]) and (.image.tag | type == "string" and test($pin))' >/dev/null 2>&1; then
    printf 'promotion-guard: %q must hold image.tag and nothing else, a main build by digest (main-<sha7>@sha256:<digest>)\n' "$p" >&2
    bad=1
  fi
done
[ "$bad" = 0 ] && printf 'promotion-guard: %d image-tags file(s), each a main build by digest, nothing else\n' "${#paths[@]}"
exit "$bad"
