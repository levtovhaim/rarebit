#!/usr/bin/env bash
# A promotion pull request changes image tags and nothing else (ADR 0084).
#
#   bash promotion-guard.sh <base>     ci.yml's ci-ok job, on a pull request from a promote/ branch or opened by the
#                                      promoter App, with the base commit's own copy of this script
#   bash ci/promotion-guard.sh --stdin the changed paths one per line on stdin: ci/promote.sh, from main's own copy,
#                                      on GitHub's compare of a promotion branch with main (paths only)
#   bash ci/promotion-guard.sh --file <path>  one file's content: the deploy check (deploy/test/render.sh), on every
#                                      environment's pins
#
# The promoter GitHub App opens those pull requests and turns on auto-merge, the files they change have no code owner
# (.github/CODEOWNERS), and no approval is required: they merge once ci-ok passes. This keeps that lane narrow:
#   - every path the branch adds, changes, deletes or renames is a deploy/envs/<env>/<service>/image-tags.yaml for a
#     service in deploy/apps (an environment's add-ons are never one), and still exists;
#   - each holds image.tag and nothing else, a main build by digest: main-<sha7>@sha256:<64 hex>. The repository
#     isn't the file's to say (deploy/apps/<service> names it). The digest is the promoter App's to get right: main's
#     and pull requests' images share a package (ADR 0185), so no check here can tell whose build a digest is. The
#     check matches the file's text, not what a parser makes of it: yq -o=json drops a merge key (<<) that Helm
#     applies.
# ci-ok runs the BASE commit's copy, not the pull request's: the App may write any file but a workflow, so a branch
# that also rewrote this script, or ci-ok.sh, still fails here.
#
# Exits 0 when the change is a promotion, 1 when it isn't (each reason printed), 2 on bad input.
set -euo pipefail

die() {
  printf 'promotion-guard: %s\n' "$*" >&2
  exit 2
}

# The whole file: comment lines in printable ASCII (a lone CR or a Unicode line break would end the comment for a
# YAML parser), then exactly these two lines, as ci/promote.sh and deploy/push-images.sh write them.
pin=$'^(#[ -~]*\n)*image:\n  tag: main-[0-9a-f]{7}@sha256:[0-9a-f]{64}\n$'

# pin_only <file>: a regular file (no symlink) that holds an image pin and nothing else
pin_only() {
  local LC_ALL=C text
  [ -f "$1" ] && [ ! -L "$1" ] || return 1
  # read succeeds only when it meets a NUL byte; without one it reads the whole file and fails at the end.
  if IFS= read -r -d '' text <"$1"; then return 1; fi
  [[ $text =~ $pin ]]
}

if [ "${1:-}" = --file ]; then
  [ $# -eq 2 ] || die "usage: bash ci/promotion-guard.sh --file <path>"
  pin_only "$2" && exit 0
  printf 'promotion-guard: %q must hold image.tag and nothing else, a main build by digest\n' "$2" >&2
  exit 1
fi

[ $# -eq 1 ] || die "usage: bash ci/promotion-guard.sh <base> | --stdin | --file <path>"
root="$(git rev-parse --show-toplevel 2>/dev/null)" || die "run it inside the repository"
contents=false
if [ "$1" = --stdin ]; then
  mapfile -t paths
else
  base=$1
  git rev-parse --verify --quiet "$base^{commit}" >/dev/null || die "no commit $base"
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
  if [ ! -e "$root/$p" ] && [ ! -L "$root/$p" ]; then
    printf 'promotion-guard: %q is deleted: a promotion changes a pin, never removes one\n' "$p" >&2
    bad=1
  elif ! pin_only "$root/$p"; then
    printf 'promotion-guard: %q must hold image.tag and nothing else, a main build by digest (main-<sha7>@sha256:<digest>), as ci/promote.sh writes it\n' "$p" >&2
    bad=1
  fi
done
[ "$bad" = 0 ] && printf 'promotion-guard: %d image-tags file(s), each a main build by digest, nothing else\n' "${#paths[@]}"
exit "$bad"
